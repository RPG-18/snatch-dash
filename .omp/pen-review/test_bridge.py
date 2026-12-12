import json
from pathlib import Path
import re
import unittest
from unittest.mock import AsyncMock

from bridge import DESIGN_TOOLS, MARKER, PNG, READ_TOOLS, PenBridge, PenError, focused_uri

URI = "file:///tmp/test.pen"


def result(value):
    return {"text": "## Print output\n" + MARKER + json.dumps(value)}


def rollback(edit_id="JF9NS"):
    return {
        "hasError": True,
        "details": {"isError": True, "serverName": "pencil", "mcpToolName": "execute"},
        "text": (
            "MCP failure\nserver: pencil\ntool: execute\ntransport: stdio\n"
            "stage: protocol\nfailure: json_rpc\nretryable: no\n"
            "message: MCP error -32603: ### Failure during operation execution\n\n"
            "#### Errors in the input code:\n```\nFailed to execute: node not found\n```\n\n"
            "- All operations in this block have been rolled back.\n"
            "- IMPORTANT: Fix this by calling `execute` again with the `edits` parameter instead of "
            "regenerating the whole snippet\n"
            f'- `editId`: "{edit_id}"\n'
            "code: -32603\nnext: Address the server-reported MCP error before retrying."
        ),
    }


def update(node):
    return {"op": "update", "id": node, "data": {"x": 1}}


class BridgeTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.execute = AsyncMock()
        self.save = AsyncMock(return_value={"text": "Saved the document."})
        self.bridge = PenBridge(URI, self.execute, self.save)
        self.addCleanup(self.bridge.close)

    async def test_names_are_literal_data_and_uri_is_bound(self):
        name = 'Quote "\n); Delete("screen"); //'
        self.bridge.begin_design()
        self.execute.return_value = result(["created"])
        applied = await self.bridge.apply([{"op": "insert", "parent": "page", "data": {"name": name}}])
        self.assertEqual(applied, {"ids": ["created"], "warnings": []})
        request = self.execute.call_args.args[0]
        self.assertEqual(request["uri"], URI)
        line, = [line for line in request["input"].splitlines() if "Insert(" in line]
        self.assertEqual(json.loads(line.removeprefix('ids.push(Insert("page",').removesuffix('));'))["name"], name)
        await self.bridge.save()
        self.save.assert_awaited_once_with({"uri": URI})

    async def test_invalid_batch_never_reaches_mcp(self):
        self.bridge.begin_design()
        valid = {"op": "delete", "id": "screen"}
        for invalid in ({"op": "WriteAsset", "path": "test"}, {**valid, "uri": "other"},
                        {**valid, "id": "../other"}, {**valid, "edits": []},
                        {"op": "update", "id": "screen", "data": {"url": "/tmp/somefile"}},
                        {"op": "update", "id": "screen", "data": {"x": float("nan")}}):
            with self.subTest(invalid=invalid), self.assertRaises(ValueError):
                await self.bridge.apply([valid, invalid])
        with self.assertRaises(TypeError):
            await self.bridge.preview("screen", path="/tmp/other.png")
        with self.assertRaises(TypeError):
            await self.bridge.save(uri="file:///other.pen")
        self.execute.assert_not_awaited()
        self.save.assert_not_awaited()

    async def test_read_only_dispatch_has_no_writes(self):
        dispatch = dict(zip(DESIGN_TOOLS, (self.bridge.pages, self.bridge.node, self.bridge.variables,
                                          self.bridge.preview, self.bridge.apply_or_repair, self.bridge.save)))
        reviewer = {name: dispatch[name] for name in READ_TOOLS}
        for name in ("pen_apply", "pen_repair", "pen_save"):
            with self.assertRaises(KeyError):
                await reviewer[name]()
        self.execute.assert_not_awaited()
        self.save.assert_not_awaited()

    async def test_unknown_node_and_failed_save(self):
        self.execute.return_value = result(None)
        with self.assertRaisesRegex(PenError, "not found"):
            await self.bridge.node("missing")
        self.bridge.begin_design()
        self.save.return_value = {"hasError": True, "text": "permission denied"}
        with self.assertRaisesRegex(PenError, "permission denied"):
            await self.bridge.save()
        self.assertFalse(self.bridge.saved)
        with self.assertRaisesRegex(PenError, "unconfirmed"):
            await self.bridge.save()
        self.save.assert_awaited_once()

    async def test_ambiguous_write_is_not_replayed(self):
        self.bridge.begin_design()
        self.execute.side_effect = TimeoutError
        batch = [{"op": "delete", "id": "screen"}]
        with self.assertRaises(TimeoutError):
            await self.bridge.apply(batch)
        with self.assertRaisesRegex(PenError, "unconfirmed"):
            await self.bridge.apply(batch)
        with self.assertRaisesRegex(PenError, "unconfirmed"):
            await self.bridge.repair([update("corrected")])
        self.assertIsNone(self.bridge.pending_edit)
        self.execute.assert_awaited_once()

    async def test_parent_can_repair_confirmed_rollback_after_node_inspection(self):
        self.bridge.begin_design()
        self.execute.side_effect = [rollback(), result({"id": "screen"}), result(["created", None])]
        invalid = [update("missing")]
        with self.assertRaisesRegex(PenError, "rolled back") as raised:
            await self.bridge.apply(invalid)
        self.assertNotIn("JF9NS", str(raised.exception))
        initial = self.execute.call_args.args[0]
        self.assertEqual(self.bridge.pending_edit["edit_id"], "JF9NS")
        self.assertIn("All operations in this block have been rolled back.",
                      self.bridge.pending_edit["evidence"])
        self.assertFalse(self.bridge.uncertain)
        corrected = [{"op": "insert", "parent": "screen", "data": {"name": "new"}}, update("screen")]
        with self.assertRaisesRegex(PenError, "requires repair"):
            await self.bridge.apply(corrected)
        with self.assertRaisesRegex(PenError, "requires repair"):
            await self.bridge.save()
        self.assertEqual(await self.bridge.node("screen"), {"id": "screen"})
        with self.assertRaisesRegex(ValueError, "not resend"):
            await self.bridge.repair(invalid)
        with self.assertRaises(ValueError):
            await self.bridge.repair([{**corrected[1], "editId": "external"}])
        self.assertEqual(await self.bridge.repair(corrected), {"ids": ["created", None], "warnings": []})
        repair = self.execute.call_args.args[0]
        self.assertEqual(set(repair), {"uri", "description", "editId", "edits"})
        self.assertEqual((repair["uri"], repair["editId"]), (URI, "JF9NS"))
        patch, = repair["edits"]
        self.assertEqual(patch["find"], initial["input"])
        self.assertIn('Insert("screen",{"name":"new"})', patch["replace"])
        self.assertNotIn('Update("missing"', patch["replace"])
        self.assertEqual(self.execute.await_count, 3)
        self.assertIsNone(self.bridge.pending_edit)
        await self.bridge.save()
        self.save.assert_awaited_once_with({"uri": URI})
        self.assertTrue(self.bridge.saved)

    async def test_repeated_repair_patches_latest_confirmed_template_and_timeout_latches(self):
        self.bridge.begin_design()
        self.execute.side_effect = [rollback(), rollback(), TimeoutError]
        with self.assertRaisesRegex(PenError, "rolled back"):
            await self.bridge.apply_or_repair([update("original")])
        with self.assertRaisesRegex(PenError, "rolled back"):
            await self.bridge.apply_or_repair([update("first")])
        first = self.execute.call_args.args[0]
        with self.assertRaises(TimeoutError):
            await self.bridge.repair([update("second")])
        second = self.execute.call_args.args[0]
        self.assertEqual(first["editId"], second["editId"])
        self.assertEqual(first["edits"][0]["replace"], second["edits"][0]["find"])
        self.assertIsNone(self.bridge.pending_edit)
        self.assertTrue(self.bridge.uncertain)
        for mutate in (self.bridge.apply_or_repair, self.bridge.repair):
            with self.assertRaisesRegex(PenError, "unconfirmed"):
                await mutate([update("third")])
        with self.assertRaisesRegex(PenError, "unconfirmed"):
            await self.bridge.save()
        self.assertEqual(self.execute.await_count, 3)
        self.save.assert_not_awaited()

    async def test_edit_id_without_rollback_does_not_authorize_repair(self):
        self.bridge.begin_design()
        failure = rollback()
        failure["text"] = failure["text"].replace(
            "- All operations in this block have been rolled back.\n", ""
        )
        self.execute.return_value = failure
        with self.assertRaisesRegex(PenError, "did not confirm"):
            await self.bridge.apply([update("missing")])
        self.assertIsNone(self.bridge.pending_edit)
        with self.assertRaisesRegex(PenError, "unconfirmed"):
            await self.bridge.repair([update("screen")])
        self.execute.assert_awaited_once()

    async def test_successful_apply_and_repair_report_server_warnings_without_resending(self):
        self.bridge.begin_design()
        warning = "- `height` was ignored for this node.\n  The node uses layout sizing."
        message = result([None, "new"])["text"] + "\n\n## Warnings\n" + warning
        success = {"text": "truncated summary", "details": {"rawContent": [{"type": "text", "text": message}]}}
        self.execute.side_effect = [success, rollback(), success]
        batch = [update("screen"), {"op": "insert", "parent": "page", "data": {"name": "new"}}]
        expected = {"ids": [None, "new"], "warnings": [warning]}
        self.assertEqual(await self.bridge.apply(batch), expected)
        with self.assertRaisesRegex(PenError, "rolled back"):
            await self.bridge.apply([update("missing")])
        self.assertEqual(await self.bridge.repair(batch), expected)
        self.assertEqual(self.execute.await_count, 3)
        self.assertIsNone(self.bridge.pending_edit)

    async def test_pages_preserve_active_nonfirst_page(self):
        pages = [
            {"id": "first", "name": "First", "isActive": False},
            {"id": "second", "name": "Second", "isActive": True},
        ]
        self.execute.return_value = result(pages)
        self.assertEqual(await self.bridge.pages(), pages)

    async def test_variable_names_are_distinct_from_asset_or_prototype_fields(self):
        self.bridge.begin_design()
        self.execute.return_value = result([None])
        definition = {"type": "number", "value": 1}
        variables = {name: definition for name in ("path", "url", "uri", "scriptUri", "theme/spacing")}
        operation = {"op": "setVariables", "variables": variables}
        await self.bridge.apply([operation])
        self.assertEqual(self.bridge.affected, {f"${name}" for name in variables})
        for invalid in (
            {"__proto__": definition}, {"constructor": definition}, {"prototype": definition},
            {"$path": definition}, {"path": {**definition, "uri": "file:///elsewhere"}},
            {"path": {**definition, "value": {"path": "file:///elsewhere"}}},
            {"path": {**definition, "value": {"prototype": {}}}},
        ):
            with self.subTest(invalid=invalid), self.assertRaises(ValueError):
                await self.bridge.apply([{**operation, "variables": invalid}])
        self.execute.assert_awaited_once()

    async def test_preview_keeps_unaffected_frame_but_refreshes_consumer(self):
        exports = []

        async def execute(request):
            snippet = request["input"]
            if not snippet.startswith("Export("):
                return result([None])
            frame, directory = re.fullmatch(r'Export\(\["(\w+)"\],"png",(".+")\);', snippet).groups()
            exports.append(frame)
            (Path(json.loads(directory)) / f"{frame}.png").write_bytes(PNG)
            return {"text": "Exported"}

        self.execute.side_effect = execute
        consumer = await self.bridge.preview("consumer")
        other = await self.bridge.preview("other")
        self.assertEqual(await self.bridge.preview("consumer"), consumer)
        self.bridge.begin_design()
        await self.bridge.apply([{"op": "update", "id": "child", "data": {"x": 1}}])
        await self.bridge.save()
        self.bridge.finish_design([], {"child": ["shared"], "shared": ["consumer"]},
                                  impact_known=True, known_roots={"consumer", "other"})
        self.assertEqual(await self.bridge.preview("other"), other)
        self.assertNotEqual(await self.bridge.preview("consumer"), consumer)
        self.assertEqual(exports, ["consumer", "other", "consumer"])

    def test_requires_exact_focused_document(self):
        current = {"text": f"## Open Documents\n- `{URI}`: test.pen (most recently focused)\n- `file:///elsewhere/test.pen`: test.pen"}
        self.assertEqual(focused_uri(current, URI), URI)
        with self.assertRaises(PenError):
            focused_uri(current, "file:///elsewhere/test.pen")
