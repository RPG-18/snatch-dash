import asyncio
import json
from types import SimpleNamespace
import unittest
from unittest.mock import AsyncMock, patch

from bridge import DESIGN_TOOLS, READ_TOOLS
import workflow as w

TASK_ID = "a" * 32
URI = "file:///tmp/one.pen"


def start():
    return w.new_state(TASK_ID, "Find and confirm a destination", URI, {"A": ["ready"]})


def design(*fixed):
    return {"uri": URI, "frames": {"A": {"ready": "frame"}}, "dependencies": {}, "affected": ["frame"],
            "impact_known": True, "fixed": list(fixed)}


def finding(component, severity="MAJOR", **extras):
    return {"severity": severity, "screen": "Search", "variant": "A", "component": component,
            "node_id": "frame", "problem": "No actionable label", "criterion": "Identify the target", **extras}


def scores_for(*variants):
    return {variant: {criterion: {"status": "scored", "score": 7, "reason": "Observed in search frame"}
                      for criterion in w.DEFAULT_CRITERIA} for variant in variants}


def review(*findings, checks=None, verdict="CHANGES_REQUIRED", complete=True, **extras):
    return {"verdict": verdict, "coverage_complete": complete, "coverage": "Search frame",
            "scores": scores_for("A"), "checks": checks or {}, "findings": list(findings), **extras}


def worker_result(step, report, **overrides):
    role, selector, _ = w.pass_spec(step)
    return {"details": {"results": [{"id": w.worker_name(TASK_ID, step), "agent": role, "exitCode": 0,
                                    "resolvedModelIdentity": selector.rsplit(":", 1)[0],
                                    "resolvedThinkingLevel": selector.rsplit(":", 1)[1],
                                    "output": json.dumps(report), **overrides}]}}


def frozen_r3():
    one, two, minor = "UX-001", "UX-002", "UX-003"
    state = through_r1(finding("List"), finding("CTA"), finding("Decoration", "MINOR"))
    state = complete(state, "D2", design(one), one)
    state = complete(state, "R2", review(checks=verified(one)))
    return complete(state, "D3", design(two, minor), two, minor)


def verified(*ids):
    return {key: {"verified": True, "evidence": "Read frame and observed label"} for key in ids}


def complete(state, step, result, *approved):
    call = w.reserve(state, step, approved)
    payload, worker = w.worker_output(call, worker_result(step, result))
    return w.settle(state, step, payload, worker)


def through_r1(*findings):
    return complete(complete(start(), "D1", design()), "R1", review(*findings))


class WorkflowTests(unittest.TestCase):
    def test_r1_positive_verdicts_and_minor_only_budget(self):
        for verdict, reason in [("APPROVED", "APPROVED"), ("APPROVED_WITH_NOTES", "APPROVED_WITH_NOTES"),
                                ("CHANGES_REQUIRED", "NO_MATERIAL_FINDINGS")]:
            with self.subTest(verdict=verdict):
                state = complete(start(), "D1", design())
                self.assertEqual(w.next_step(state), "R1")
                state = complete(state, "R1", review(finding("Decoration", "MINOR"), verdict=verdict))
                self.assertEqual(state["stop"]["reason"], reason)
                self.assertEqual([call["step"] for call in state["calls"]], ["D1", "R1"])
                self.assertIsNone(w.next_step(state))

    def test_confirmed_fix_retains_id_and_only_carries_unaffected_scores(self):
        key = "UX-001"
        frames = {"A": {"ready": "frame"}, "B": {"ready": "frame_b"}}
        state = w.new_state(TASK_ID, "Find and confirm a destination", URI, {"A": ["ready"], "B": ["ready"]})
        state = complete(state, "D1", {**design(), "frames": frames})
        state = complete(state, "R1", review(finding("CTA"), scores=scores_for("A", "B")))
        state = complete(state, "D2", {**design(key), "frames": frames}, key)
        self.assertEqual(state["issues"][key]["status"], "FIXED")
        self.assertEqual(w.next_step(state), "R2")
        w.reserve(state, "R2")
        with self.assertRaisesRegex(ValueError, "every criterion on A"):
            w.settle(state, "R2", review(checks=verified(key), verdict="APPROVED", scores={}), {})
        state = w.settle(state, "R2", review(checks=verified(key), verdict="APPROVED"), {})
        self.assertEqual(state["issues"][key]["status"], "VERIFIED")
        self.assertEqual(state["issues"][key]["resolved_at_revision"], "D2")
        self.assertEqual(len(state["calls"]), 4)
        self.assertEqual(state["stop"]["reason"], "APPROVED")
        self.assertEqual(state["reviews"][-1]["scores"]["A"]["criteria"]["actions"]["review"], "R2")
        self.assertEqual(state["reviews"][-1]["scores"]["B"]["criteria"]["actions"]["review"], "R1")

    def test_r1_needs_explicit_coverage_for_every_criterion_and_variant(self):
        frames = {"A": {"ready": "frame"}, "B": {"ready": "frame_b"}}
        state = w.new_state(TASK_ID, "Find a destination", URI, {"A": ["ready"], "B": ["ready"]})
        state = complete(state, "D1", {**design(), "frames": frames})
        w.reserve(state, "R1")
        with self.assertRaisesRegex(ValueError, "every criterion on B"):
            w.settle(state, "R1", review(verdict="APPROVED"), {})
        scores = scores_for("A", "B")
        del scores["B"]["accessibility"]
        with self.assertRaisesRegex(ValueError, "every criterion on B"):
            w.settle(state, "R1", review(verdict="APPROVED", scores=scores), {})
        scores["B"]["accessibility"] = {"status": "unverified", "score": None, "reason": "PNG unavailable"}
        result = w.settle(state, "R1", review(verdict="APPROVED", scores=scores), {})
        self.assertEqual(result["stop"]["reason"], "INSUFFICIENT_COVERAGE")
        self.assertFalse(result["reviews"][-1]["coverage_complete"])
        self.assertEqual(result["reviews"][-1]["verdict"], "APPROVED")
        scores["B"]["accessibility"] = {"status": "inapplicable", "score": None, "reason": "No interactive elements"}
        result = w.settle(state, "R1", review(verdict="APPROVED", scores=scores), {})
        self.assertEqual(result["stop"]["reason"], "APPROVED")
        self.assertEqual(result["reviews"][-1]["scores"]["B"]["mean"], 7.0)

    def test_score_status_and_score_must_agree(self):
        state = complete(start(), "D1", design())
        w.reserve(state, "R1")
        for status, value, reason in [("scored", None, "missing"), ("unverified", 7, "not read"),
                                      ("inapplicable", 0, "why"), ("unknown", None, "why"),
                                      ("scored", True, "why"), ("scored", 11, "why"), ("scored", 7, " ")]:
            with self.subTest(status=status, value=value):
                scores = scores_for("A")
                scores["A"]["actions"] = {"status": status, "score": value, "reason": reason}
                with self.assertRaises(ValueError):
                    w.settle(state, "R1", review(verdict="APPROVED", scores=scores), {})

    def test_rejection_and_deferral_of_last_open_material_issue_stop_without_approval(self):
        for status, reason in [("REJECTED", "MATERIAL_FINDINGS_REJECTED_BY_USER"),
                               ("DEFERRED", "UNRESOLVED_DEFERRED_FINDINGS")]:
            with self.subTest(status=status):
                state = through_r1(finding("CTA"), finding("List"))
                with patch.multiple(w, pen_state=state), patch.object(w, "persist"):
                    w.record_user_decision("Other goal", issue_id="UX-002", status="REJECTED")
                    self.assertEqual(w.next_step(w.pen_state), "D2")
                    result = w.record_user_decision("User decided", issue_id="UX-001", status=status)
                    self.assertIsNone(w.next_step(w.pen_state))
                    self.assertEqual(result["stop"]["reason"], reason)
                    self.assertEqual(result["last_review"]["verdict"], "CHANGES_REQUIRED")
                    restored = w.load_journal(TASK_ID, w.journal_text(w.pen_state))
                    self.assertEqual(restored["stop"]["reason"], reason)

    def test_r3_checks_only_material_fixes_and_keeps_unchecked_minor_fixed(self):
        state = frozen_r3()
        payload = w.assignment(state, "R3", [])
        self.assertEqual(payload["revision_fixes"], ["UX-002"])
        self.assertEqual([issue["id"] for issue in payload["issues"]], ["UX-002"])
        w.reserve(state, "R3")
        with self.assertRaisesRegex(ValueError, "outside the review"):
            w.settle(state, "R3", review(checks=verified("UX-002", "UX-003")), {})
        final = w.settle(state, "R3", review(checks=verified("UX-002"), verdict="APPROVED"), {})
        self.assertEqual(final["issues"]["UX-003"]["status"], "FIXED")
        self.assertEqual(final["issues"]["UX-002"]["status"], "VERIFIED")

    def test_budget_limit_wins_over_conflicting_verdict_and_product_question(self):
        one, two, three = "UX-001", "UX-002", "UX-003"
        state = through_r1(finding("A"), finding("B"), finding("C"))
        state = complete(state, "D2", design(one), one)
        state = complete(state, "R2", review(checks=verified(one)))
        state = complete(state, "D3", design(two), two)
        state = complete(state, "R3", review(checks=verified(two), verdict="APPROVED", product_decision="Change audience?"))
        self.assertEqual(state["issues"][three]["status"], "OPEN")
        self.assertEqual(state["stop"]["reason"], "REVIEW_LIMIT_REACHED")
        self.assertEqual(len(state["calls"]), 6)
        with self.assertRaises(ValueError):
            w.reserve(state, "R4")

    def test_failed_fix_reopens_and_stops_without_progress(self):
        key = "UX-001"
        state = complete(through_r1(finding("CTA")), "D2", design(key), key)
        state = complete(state, "R2", review(checks={key: {"verified": False, "evidence": "Label still missing"}}))
        self.assertEqual(state["stop"]["reason"], "NO_MATERIAL_PROGRESS")
        self.assertEqual(state["issues"][key]["status"], "OPEN")
        self.assertIsNone(state["issues"][key]["resolved_at_revision"])

    def test_product_decision_conflict_and_incomplete_coverage_are_terminal(self):
        for kwargs, expected in [({"product_decision": "Which target user?"}, "PRODUCT_DECISION_NEEDED"),
                                 ({"verdict": "APPROVED"}, "CONFLICTING_VERDICT"),
                                 ({"complete": False}, "INSUFFICIENT_COVERAGE")]:
            with self.subTest(reason=expected):
                state = complete(complete(start(), "D1", design()), "R1", review(finding("CTA"), **kwargs))
                self.assertEqual(state["stop"]["reason"], expected)
                self.assertIsNone(w.next_step(state))
        incomplete = complete(complete(start(), "D1", design()), "R1", review(complete=False, verdict="APPROVED"))
        self.assertEqual(incomplete["stop"]["reason"], "INSUFFICIENT_COVERAGE")

    def test_same_review_open_finding_overrides_contradictory_fix_check(self):
        key = "UX-001"
        state = complete(through_r1(finding("CTA")), "D2", design(key), key)
        state = complete(state, "R2", review(finding("CTA", id=key), checks=verified(key), verdict="APPROVED"))
        self.assertEqual(state["issues"][key]["status"], "OPEN")
        self.assertIsNone(state["issues"][key]["resolved_at_revision"])
        self.assertEqual(state["stop"]["reason"], "CONFLICTING_VERDICT")
        self.assertEqual(state["reviews"][-1]["verified_material"], [])

    def test_only_evidenced_regression_reopens_verified_id(self):
        key = "UX-001"
        state = complete(through_r1(finding("CTA"), finding("List")), "D2", design(key), key)
        state = complete(state, "R2", review(checks=verified(key)))
        w.update_findings(state, "R3", [finding("CTA"), finding("CTA", origin="regression")])
        self.assertEqual(state["issues"][key]["status"], "VERIFIED")
        w.update_findings(state, "R3", [finding("CTA", origin="regression", regression_evidence="New frame lost label")])
        self.assertEqual(state["issues"][key]["status"], "OPEN")
        self.assertEqual(len(state["issues"]), 2)

    def test_automatic_dedup_needs_exact_node_id_but_explicit_id_can_follow_replacement(self):
        first, second = finding("CTA", node_id="Frame"), finding("CTA", node_id="frame")
        state = through_r1(first, second, first)
        self.assertEqual([issue["node_id"] for issue in state["issues"].values()], ["Frame", "frame"])
        w.update_findings(state, "R2", [finding("CTA", node_id="Replacement", id="UX-001"),
                                        finding("CTA", node_id="Replacement")])
        self.assertEqual([issue["node_id"] for issue in state["issues"].values()], ["Replacement", "frame"])

    def test_failed_r3_spends_slot_and_keeps_failure_detail(self):
        state = frozen_r3()
        w.reserve(state, "R3")
        state = w.load_journal(TASK_ID, w.journal_text(state))
        w.record_failure(state, "Review worker ended without usable output")
        restored = w.load_journal(TASK_ID, w.journal_text(state))
        self.assertEqual(restored["stop"], {"reason": "REVIEW_LIMIT_REACHED",
                                            "detail": "Review worker ended without usable output"})
        self.assertEqual(restored["calls"][-1]["status"], "FAILED")
        self.assertEqual(restored["issues"]["UX-002"]["status"], "FIXED")
        self.assertEqual(restored["reviews"][-1]["step"], "R2")
        self.assertIsNone(w.next_step(restored))

    def test_restart_rejects_mismatched_budget_state(self):
        for corrupt in [
            lambda state: state.update(pending=None),
            lambda state: state["calls"][-1].update(name="other"),
            lambda state: state.update(stop={"reason": "APPROVED", "detail": None}),
            lambda state: state["issues"].clear(),
            lambda state: state["calls"][-1].update(number=6),
        ]:
            with self.subTest(corrupt=corrupt):
                state = through_r1(finding("CTA"))
                w.reserve(state, "D2", ("UX-001",))
                corrupt(state)
                with self.assertRaises(ValueError):
                    w.load_journal(TASK_ID, w.journal_text(state))

    def test_unsettled_reservation_survives_resume_and_prevents_parallel_dispatch(self):
        state = start()
        w.reserve(state, "D1")
        restored = w.load_journal(TASK_ID, w.journal_text(state))
        self.assertEqual(restored["pending"], 1)
        for step in ("D1", "R1"):
            with self.assertRaises(ValueError):
                w.reserve(restored, step)
        w.record_failure(restored, "Interrupted before any verdict")
        self.assertEqual(len(restored["calls"]), 1)
        self.assertEqual(restored["stop"]["reason"], "UNCONFIRMED")
        self.assertIsNone(w.next_step(restored))


class DispatchTests(unittest.IsolatedAsyncioTestCase):
    async def test_real_call_path_reserves_first_and_never_grants_reviewer_writes(self):
        state = complete(start(), "D1", design())
        journal = []

        async def task(request):
            self.assertEqual(journal[-1]["pending"], 2)
            item, = request["tasks"]
            self.assertEqual(tuple(item["tools"]), READ_TOOLS)
            self.assertFalse(set(DESIGN_TOOLS[len(READ_TOOLS):]) & set(item["tools"]))
            self.assertEqual(item["model"], "openai-codex/gpt-6.2-sol:medium")
            self.assertEqual(item["name"], journal[-1]["calls"][-1]["name"])
            self.assertLessEqual(len(item["name"]), 32)
            return worker_result("R1", review(verdict="APPROVED"))

        tool = SimpleNamespace(defined=lambda: DESIGN_TOOLS, task=task, mcp__pencil_get_app_state=AsyncMock(
            return_value={"text": f"- `{URI}`: one.pen (most recently focused)"}))
        with patch.multiple(w, pen_state=state, pen_runtime=object(), tool=tool, create=True), patch.object(
            w, "persist", side_effect=lambda state: journal.append(w.load_journal(TASK_ID, w.journal_text(state)))
        ):
            final = await w.run_pass("R1")
            self.assertEqual(final["stop"]["reason"], "APPROVED")
            self.assertIsNone(journal[-1]["pending"])

    async def test_live_r3_failure_reports_limit_with_original_failure_detail(self):
        state = frozen_r3()
        task = AsyncMock(return_value=worker_result("R3", {}, exitCode=1, error="Worker aborted review"))
        tool = SimpleNamespace(defined=lambda: DESIGN_TOOLS, task=task, mcp__pencil_get_app_state=AsyncMock(
            return_value={"text": f"- `{URI}`: one.pen (most recently focused)"}))
        journal = []
        with patch.multiple(w, pen_state=state, pen_runtime=object(), tool=tool, create=True), patch.object(
            w, "persist", side_effect=lambda state: journal.append(w.journal_text(state))
        ):
            with self.assertRaisesRegex(ValueError, "Worker aborted review"):
                await w.run_pass("R3")
            final = w.load_journal(TASK_ID, journal[-1])
            self.assertEqual(final["stop"], {"reason": "REVIEW_LIMIT_REACHED", "detail": "Worker aborted review"})
            self.assertEqual(w.next_step(final), None)
            self.assertEqual(final["reviews"][-1]["step"], "R2")
        task.assert_awaited_once()

    async def test_exact_model_refusal_spends_attempt_without_relaunch(self):
        task = AsyncMock(return_value={"hasError": True, "text": "selector refused"})
        tool = SimpleNamespace(defined=lambda: DESIGN_TOOLS, task=task, mcp__pencil_get_app_state=AsyncMock(
            return_value={"text": f"- `{URI}`: one.pen (most recently focused)"}))
        with patch.multiple(w, pen_state=start(), pen_runtime=SimpleNamespace(begin_design=lambda: None), tool=tool,
                            create=True), patch.object(w, "persist"):
            with self.assertRaisesRegex(ValueError, "selector refused"):
                await w.run_pass("D1")
            with self.assertRaisesRegex(ValueError, "No admissible pass"):
                await w.run_pass("D1")
            task.assert_awaited_once()
            self.assertEqual(task.call_args.args[0]["tasks"][0]["model"], "openai-codex/gpt-6.3-astra:high")
            self.assertEqual(w.pen_state["calls"][0]["status"], "FAILED")

    def test_returned_fallback_model_or_effort_is_not_accepted(self):
        call = w.reserve(complete(start(), "D1", design()), "R1")
        for changed in ({"resolvedModelIdentity": "openai-codex/gpt-6.3-astra"}, {"resolvedThinkingLevel": "low"},
                        {"resolvedModelIsFallback": True}):
            with self.subTest(changed=changed), self.assertRaisesRegex(ValueError, "could not be verified"):
                w.worker_output(call, worker_result("R1", {}, **changed))

    def test_legacy_designer_stays_on_sol_after_journal_resume(self):
        state = start()
        call = w.reserve(state, "D1", initial_design_selector="openai-codex/gpt-6.2-sol:high")
        payload, worker = w.worker_output(
            call, worker_result("D1", design(), resolvedModelIdentity="openai-codex/gpt-6.2-sol")
        )
        state = w.settle(state, "D1", payload, worker)
        state = complete(state, "R1", review(finding("CTA")))
        restored = w.load_journal(TASK_ID, w.journal_text(state))
        call = w.reserve(restored, "D2", ["UX-001"])
        item, = w.task_request(call, {})["tasks"]
        self.assertEqual(item["model"], "openai-codex/gpt-6.2-sol:high")
        with self.assertRaisesRegex(ValueError, "could not be verified"):
            w.worker_output(call, worker_result("D2", design("UX-001")))

    async def test_resume_recovers_original_review_without_dispatch_then_runs_next_pass(self):
        state = complete(start(), "D1", design())
        call = w.reserve(state, "R1")
        read = lambda path: w.journal_text(state)
        runtime = SimpleNamespace(begin_design=lambda: None, finish_design=lambda affected, *_args, **_kw: affected)
        bind = AsyncMock(return_value=runtime)
        task = AsyncMock(return_value=worker_result("D2", design("UX-001")))
        tool = SimpleNamespace(defined=lambda: DESIGN_TOOLS, task=task)
        with patch.multiple(w, pen_state=None, pen_runtime=None, tool=tool, bind_pen=bind, read=read, create=True), \
                patch.object(w, "persist") as persist:
            await w.resume_review(TASK_ID)
            bind.assert_not_awaited()
            for bad_result in [
                {"details": {"results": [], "async": {"state": "running"}}},
                worker_result("R1", review(), id=call["name"] + "2"),
                worker_result("R1", review(), truncated=True),
                worker_result("R1", {}),
                worker_result("R1", review(scores={})),
            ]:
                with self.assertRaises((ValueError, KeyError)):
                    await w.recover_review(bad_result)
                self.assertEqual(w.pen_state["pending"], 2)
            persist.assert_not_called()
            recovered = await w.recover_review(worker_result("R1", review(finding("CTA"))))
            self.assertIsNone(recovered["pending"])
            self.assertEqual(recovered["calls"][-1]["worker"]["agent_id"], call["name"])
            task.assert_not_awaited()
            with self.assertRaises(ValueError):
                await w.recover_review(worker_result("R1", review()))
            after = await w.run_pass("D2", ("UX-001",))
            bind.assert_awaited_once_with(URI)
            task.assert_awaited_once()
            self.assertEqual(after["issues"][0]["status"], "FIXED")
            self.assertEqual(w.next_step(w.pen_state), "R2")

    async def test_receipt_is_durable_before_validation_and_recoverable_from_fresh_kernel(self):
        state = complete(start(), "D1", design())
        task = AsyncMock(return_value=worker_result("R1", review(verdict="APPROVED")))
        tool = SimpleNamespace(defined=lambda: DESIGN_TOOLS, task=task, mcp__pencil_get_app_state=AsyncMock(
            return_value={"text": f"- `{URI}`: one.pen (most recently focused)"}))
        journal = []
        with patch.multiple(w, pen_state=state, pen_runtime=object(), tool=tool, create=True), patch.object(
            w, "persist", side_effect=lambda state: journal.append(w.journal_text(state))
        ), patch.object(w, "worker_output", side_effect=asyncio.CancelledError):
            with self.assertRaises(asyncio.CancelledError):
                await w.run_pass("R1")
        with patch.multiple(w, pen_state=None, pen_runtime=None, read=lambda _: journal[-1], create=True), patch.object(
            w, "persist", side_effect=lambda state: journal.append(w.journal_text(state))
        ):
            await w.resume_review(TASK_ID)
            self.assertEqual(w.pen_state["pending"], 2)
            result = await w.recover_review()
            self.assertEqual(result["last_review"]["verdict"], "APPROVED")
            self.assertEqual(result["stop"]["reason"], "APPROVED")
            restored = w.load_journal(TASK_ID, journal[-1])
            self.assertIsNone(restored["pending"])
            self.assertEqual(restored["calls"][-1]["status"], "COMPLETED")
        task.assert_awaited_once()

    async def test_pending_design_cannot_be_recovered_from_worker_output(self):
        state = start()
        w.reserve(state, "D1")
        with patch.multiple(w, pen_state=state), patch.object(w, "persist") as persist:
            with self.assertRaisesRegex(ValueError, "design passes cannot be recovered"):
                await w.recover_review(worker_result("D1", design()))
            self.assertEqual(w.pen_state["pending"], 1)
            persist.assert_not_called()

    async def test_pending_worker_receipt_cannot_close_a_design_reservation(self):
        task = AsyncMock(return_value={"details": {"results": [], "async": {"state": "running"}}})
        tool = SimpleNamespace(defined=lambda: DESIGN_TOOLS, task=task, mcp__pencil_get_app_state=AsyncMock(
            return_value={"text": f"- `{URI}`: one.pen (most recently focused)"}))
        with patch.multiple(w, pen_state=start(), pen_runtime=SimpleNamespace(begin_design=lambda: None), tool=tool,
                            create=True), patch.object(w, "persist") as persist:
            with self.assertRaisesRegex(ValueError, "remains frozen"):
                await w.run_pass("D1")
            with self.assertRaisesRegex(ValueError, "No admissible pass"):
                await w.run_pass("R1")
            persist.assert_called_once()
            task.assert_awaited_once()
            self.assertEqual(w.pen_state["pending"], 1)

    async def test_cancelled_dispatch_leaves_durable_reservation(self):
        tool = SimpleNamespace(defined=lambda: DESIGN_TOOLS, task=AsyncMock(side_effect=asyncio.CancelledError),
                               mcp__pencil_get_app_state=AsyncMock(return_value={"text": f"- `{URI}`: one.pen (most recently focused)"}))
        with patch.multiple(w, pen_state=start(), pen_runtime=SimpleNamespace(begin_design=lambda: None), tool=tool,
                            create=True), patch.object(w, "persist") as persist:
            with self.assertRaises(asyncio.CancelledError):
                await w.run_pass("D1")
            persist.assert_called_once()
            self.assertEqual(persist.call_args.args[0]["pending"], 1)
            self.assertIsNone(w.next_step(w.pen_state))
