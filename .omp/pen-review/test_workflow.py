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


def review(*findings, checks=None, verdict="CHANGES_REQUIRED", complete=True, **extras):
    return {"verdict": verdict, "coverage_complete": complete, "coverage": "Search frame",
            "scores": {"A": {"actions": {"score": 7, "reason": "Primary action visible"}}},
            "checks": checks or {}, "findings": list(findings), **extras}


def verified(*ids):
    return {key: {"verified": True, "evidence": "Read frame and observed label"} for key in ids}


def complete(state, step, result, *approved):
    w.reserve(state, step, approved)
    return w.settle(state, step, result, {})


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

    def test_confirmed_fix_retains_id_after_four_calls(self):
        key = "UX-001"
        state = complete(through_r1(finding("CTA")), "D2", design(key), key)
        self.assertEqual(state["issues"][key]["status"], "FIXED")
        self.assertEqual(w.next_step(state), "R2")
        state = complete(state, "R2", review(checks=verified(key), verdict="APPROVED", scores={}))
        self.assertEqual(state["issues"][key]["status"], "VERIFIED")
        self.assertEqual(state["issues"][key]["resolved_at_revision"], "D2")
        self.assertEqual(len(state["calls"]), 4)
        self.assertEqual(state["stop"]["reason"], "APPROVED")
        self.assertEqual(state["reviews"][-1]["scores"]["A"]["criteria"]["actions"]["review"], "R1")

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
            self.assertEqual(item["model"], w.MODEL + ":medium")
            return {"details": {"results": [{"id": "review", "agent": "ui-reviewer", "exitCode": 0,
                      "resolvedModelIdentity": {"provider": "openai-codex", "id": "gpt-6.2-sol"},
                      "resolvedThinkingLevel": "medium", "output": json.dumps(review(verdict="APPROVED"))}]}}

        tool = SimpleNamespace(defined=lambda: DESIGN_TOOLS, task=task, mcp__pencil_get_app_state=AsyncMock(
            return_value={"text": f"- `{URI}`: one.pen (most recently focused)"}))
        with patch.multiple(w, pen_state=state, pen_runtime=object(), tool=tool, create=True), patch.object(
            w, "persist", side_effect=lambda state: journal.append(w.load_journal(TASK_ID, w.journal_text(state)))
        ):
            final = await w.run_pass("R1")
            self.assertEqual(final["stop"]["reason"], "APPROVED")
            self.assertIsNone(journal[-1]["pending"])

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
            self.assertEqual(task.call_args.args[0]["tasks"][0]["model"], w.MODEL + ":high")
            self.assertEqual(w.pen_state["calls"][0]["status"], "FAILED")

    def test_returned_fallback_model_or_effort_is_not_accepted(self):
        row = {"id": "review", "exitCode": 0, "agent": "ui-reviewer", "resolvedModelIdentity": w.MODEL,
               "resolvedThinkingLevel": "medium", "output": "{}"}
        for changed in ({"resolvedModelIdentity": "openai-codex/gpt-6.2-astra"}, {"resolvedThinkingLevel": "low"},
                        {"resolvedModelIsFallback": True}):
            with self.subTest(changed=changed), self.assertRaisesRegex(ValueError, "could not be verified"):
                w.worker_output("R1", {"details": {"results": [{**row, **changed}]}})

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
