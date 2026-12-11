import json
from pathlib import Path
import re
import unittest
from unittest.mock import AsyncMock

from bridge import DESIGN_TOOLS, MARKER, PNG, READ_TOOLS, PenBridge, PenError, focused_uri

URI = "file:///tmp/test.pen"


def result(value):
    return {"text": "## Output\n" + MARKER + json.dumps(value)}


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
        ids = await self.bridge.apply([{"op": "insert", "parent": "page", "data": {"name": name}}])
        self.assertEqual(ids, ["created"])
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
                                          self.bridge.preview, self.bridge.apply, self.bridge.save)))
        reviewer = {name: dispatch[name] for name in READ_TOOLS}
        for name in ("pen_apply", "pen_save"):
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
