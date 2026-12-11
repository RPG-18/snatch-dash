"""Bound Pencil capability adapter; also importable outside the OMP kernel."""

import asyncio
import json
from pathlib import Path
import re
from tempfile import TemporaryDirectory, mkdtemp


READ_TOOLS = ("pen_pages", "pen_node", "pen_variables", "pen_preview")
DESIGN_TOOLS = (*READ_TOOLS, "pen_apply", "pen_save")
FIELDS = {
    "insert": ("parent", "data"),
    "copy": ("id", "parent", "data"),
    "update": ("id", "data"),
    "replace": ("id", "data"),
    "move": ("id", "parent", "index"),
    "delete": ("id",),
    "setVariables": ("variables",),
}
RETURNS_ID = {"insert", "copy", "replace"}
NODE_ID = re.compile(r"[A-Za-z0-9_-]+(?:/[A-Za-z0-9_-]+)*\Z")
PNG = b"\x89PNG\r\n\x1a\n"
MARKER = "PEN_BRIDGE_RESULT "


class PenError(RuntimeError):
    pass


def node_id(value, *, export=False):
    if not isinstance(value, str) or not NODE_ID.fullmatch(value) or (export and "/" in value):
        raise ValueError("Expected a Pen node ID" + (" (not an instance path)" if export else ""))
    return value


def literal(value):
    return json.dumps(value, allow_nan=False, ensure_ascii=True, separators=(",", ":"))


def validate_data(value):
    if isinstance(value, dict):
        if set(value) & {"__proto__", "constructor", "prototype", "scriptUri", "url", "uri", "path"}:
            raise ValueError("Node data cannot supply asset paths, URIs or prototype keys")
        if value.get("type") in ("script", "shader"):
            raise ValueError("Script and shader data are outside this adapter")
        for child in value.values():
            validate_data(child)
    elif isinstance(value, list):
        for child in value:
            validate_data(child)


def emit(expression):
    return f"Print({literal(MARKER)}+JSON.stringify({expression}));"


def compile_operations(operations):
    if type(operations) is not list or not operations:
        raise ValueError("Expected a non-empty list of operations")
    lines = ["const ids=[];"]
    for op in operations:
        if type(op) is not dict or not isinstance(op.get("op"), str) or op["op"] not in FIELDS:
            raise ValueError("Unknown Pen operation")
        name = op["op"]
        fields = FIELDS[name]
        if set(op) != {"op", *fields}:
            raise ValueError(f"Expected exactly {fields} for {name}")
        for field in fields:
            value = op[field]
            if field in ("id", "parent"):
                node_id(value)
            elif field == "index":
                if type(value) is not int or not 0 <= value < 2**53:
                    raise ValueError("Invalid move index")
            else:
                if type(value) is not dict:
                    raise ValueError(f"{field} must be a JSON object")
                validate_data(value)
        if name == "update" and set(op["data"]) & {"children", "id", "type", "ref"}:
            raise ValueError("Update cannot change children, id, type or ref")
        args = ",".join("document" if field == "parent" and op[field] == "document" else literal(op[field])
                        for field in fields)
        call = f"{name[0].upper() + name[1:]}({args})"
        lines.append(f"ids.push({call});" if name in RETURNS_ID else f"{call};ids.push(null);")
    return "\n".join([*lines, emit("ids")])


def mcp_text(result):
    if not isinstance(result, dict):
        raise PenError("Unrecognized Pencil response")
    details = result.get("details") or {}
    if (result.get("hasError") or result.get("isError") or details.get("isError") or details.get("hasError")):
        raise PenError(result.get("text") or "Pencil reported an error")
    blocks = details.get("rawContent")
    if isinstance(blocks, list):
        return "\n".join(block["text"] for block in blocks if block.get("type") == "text")
    return result.get("text") or ""


def printed(text):
    matches = [line.strip()[len(MARKER):] for line in text.split("\n") if line.strip().startswith(MARKER)]
    if len(matches) != 1:
        raise PenError(text or "Pencil did not return the expected Print result")
    try:
        return json.loads(matches[0])
    except ValueError as exc:
        raise PenError("Pencil returned an invalid Print result") from exc


def focused_uri(result, uri):
    docs = re.findall(r"^- `([^`]+)`: (.*)$", mcp_text(result), re.MULTILINE)
    focused = [candidate for candidate, label in docs if label.endswith(" (most recently focused)")]
    if focused != [uri] or sum(candidate == uri for candidate, _ in docs) != 1:
        raise PenError("The agreed Pen URI is not uniquely open and focused")
    return uri


class PenBridge:
    def __init__(self, uri, execute, save):
        self.uri = uri
        self._execute = execute
        self._save = save
        self._folder = TemporaryDirectory(prefix="omp-pen-review-")
        self._lock = asyncio.Lock()  # All child tools execute on one kernel-tool loop.
        self._versions = {}
        self._cache = {}
        self._before_design = None
        self._changes = 0
        self._saved_at = None
        self.uncertain = False
        self.affected = set()

    async def _run(self, description, snippet):
        return mcp_text(await self._execute({"uri": self.uri, "description": description, "input": snippet}))

    async def pages(self):
        result = printed(await self._run("Read bound document pages", emit("Pages()")))
        if not isinstance(result, list):
            raise PenError("Pencil did not return a page list")
        return [{"id": page["id"], "name": page["name"]} for page in result]

    async def node(self, value):
        result = printed(await self._run("Read node and immediate children", emit(f"Get({literal(node_id(value))},{{depth:1}})")))
        if not isinstance(result, dict) or not result.get("id"):
            raise PenError(f"Pen node not found: {value}")
        return result

    async def variables(self):
        result = printed(await self._run("Read bound document variables", emit("GetVariables()")))
        if not isinstance(result, dict):
            raise PenError("Pencil did not return variables")
        return result

    async def preview(self, value):
        value = node_id(value, export=True)
        async with self._lock:
            key = (self.uri, value, self._versions.get(value, 0))
            cached = self._cache.get(key)
            if cached:
                return cached
            directory = Path(mkdtemp(prefix="render-", dir=self._folder.name))
            await self._run("Export private node preview", f"Export([{literal(value)}],\"png\",{literal(str(directory))});")
            path = directory / f"{value}.png"
            if path.is_symlink() or not path.is_file():
                raise PenError(f"Pencil did not export {value}.png to the private directory")
            with path.open("rb") as file:
                if file.read(len(PNG)) != PNG:
                    raise PenError("Pencil preview is not a PNG")
            self._cache[key] = str(path)
            return str(path)

    def begin_design(self):
        if self._before_design is not None or self.uncertain:
            raise PenError("Prior Pen writes must be reconciled before another design pass")
        self._before_design = self._cache
        self._changes = 0
        self._saved_at = None
        self.affected.clear()

    @property
    def saved(self):
        return not self.uncertain and self._changes > 0 and self._saved_at == self._changes

    def finish_design(self, affected, dependencies, *, impact_known, known_roots):
        if not self.saved or self._before_design is None:
            raise PenError("No confirmed save for this design pass")
        changed = self.affected | set(affected)
        if impact_known and "document" not in changed:
            # Dependencies map a changed node (including shared components) to the
            # preview roots it affects. The parent supplies transitive coverage.
            pending = list(changed)
            while pending:
                for consumer in dependencies.get(pending.pop(), ()):
                    if consumer not in changed:
                        changed.add(consumer)
                        pending.append(consumer)
            for key, path in self._before_design.items():
                if key[1] in known_roots and key[1] not in changed:
                    self._cache.setdefault((self.uri, key[1], self._versions.get(key[1], 0)), path)
        self._before_design = None
        return sorted(changed)

    async def apply(self, operations):
        snippet = compile_operations(operations)  # Reject the entire batch before MCP.
        async with self._lock:
            if self._before_design is None or self.uncertain:
                raise PenError("No writable design pass or prior write is unconfirmed")
            self.uncertain = True  # Leave latched on errors/cancellation; never replay.
            for _, value, _ in self._cache:
                self._versions[value] = self._versions.get(value, 0) + 1
            self._cache = {}
            ids = printed(await self._run("Apply bound design operations", snippet))
            if not isinstance(ids, list) or len(ids) != len(operations):
                raise PenError("Pencil did not return operation results")
            for op, value in zip(operations, ids):
                if op["op"] in RETURNS_ID:
                    self.affected.add(node_id(value))
                elif value is not None:
                    raise PenError("Unexpected operation result from Pencil")
                if op["op"] == "setVariables":
                    self.affected.update(f"${name}" for name in op["variables"])
                if "id" in op and op["op"] != "copy":
                    self.affected.add(op["id"])
                if "parent" in op:
                    self.affected.add(op["parent"])
            self._changes += 1
            self.uncertain = False
            return ids

    async def save(self):
        async with self._lock:
            if self._before_design is None or self.uncertain:
                raise PenError("No writable design pass or prior write is unconfirmed")
            self.uncertain = True
            response = await self._save({"uri": self.uri})
            text = mcp_text(response).strip()
            structured = (response.get("details") or {}).get("structuredContent")
            acknowledged = re.fullmatch(r"(?:Document saved(?: successfully)?|Successfully saved|Saved(?: the document)?)\.?",
                                        text, re.IGNORECASE)
            addressed = any(text.rstrip(".") == prefix + target
                            for prefix in ("Saved ", "Saved: ", "Successfully saved ", "Document saved: ")
                            for target in (self.uri, f"`{self.uri}`"))
            if not (acknowledged or addressed or isinstance(structured, dict) and structured.get("success") is True):
                raise PenError(text or "Pencil did not confirm the save")
            self._saved_at = self._changes
            self.uncertain = False
            return {"saved": True, "uri": self.uri}

    def close(self):
        self._folder.cleanup()


pen_bridge = None


async def bind_pen(uri):
    """Parent only. Bind once per kernel, after verifying the exact focused URI."""
    global pen_bridge
    if pen_bridge is not None:
        raise PenError("This kernel already has a bound Pen document")
    focused_uri(await tool.mcp__pencil_get_app_state({}), uri)
    pen_bridge = PenBridge(uri, tool.mcp__pencil_execute, tool.mcp__pencil_save)
    return pen_bridge


def bound_pen():
    if pen_bridge is None:
        raise PenError("Parent has not bound the approved document")
    return pen_bridge


if "tool" in globals():
    @tool
    async def pen_pages():
        """Read page IDs and names from the bound Pen document."""
        return await bound_pen().pages()

    @tool
    async def pen_node(node_id: str):
        """Read a Pen node and its immediate children by ID."""
        return await bound_pen().node(node_id)

    @tool
    async def pen_variables():
        """Read variables from the bound Pen document."""
        return await bound_pen().variables()

    @tool
    async def pen_preview(node_id: str):
        """Export a private PNG preview by node ID; open the returned path with read."""
        return await bound_pen().preview(node_id)

    @tool
    async def pen_apply(operations: list[dict]):
        """Apply ordered Pen operations; use op plus parent/data (insert), id/parent/data (copy), id/data (update/replace), id/parent/index (move), id (delete), or variables (setVariables). Returned array is aligned with operations: real ID or null."""
        return await bound_pen().apply(operations)

    @tool
    async def pen_save():
        """Save the bound Pen document and return its URI after acknowledgement."""
        return await bound_pen().save()
