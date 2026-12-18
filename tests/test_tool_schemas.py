"""Offline checks on the tool input schemas the host advertises. Run from the repo root with host/.venv/bin/python -m pytest tests"""

import asyncio
import os
import sys
from typing import Any

import pytest
from mcp.server.mcpserver import MCPServer
from mcp.server.mcpserver.exceptions import ToolError

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "host"))
from pob_mcp import server  # noqa: E402


def _pairs(node: Any):
    if isinstance(node, dict):
        for key, value in node.items():
            yield key, value
            yield from _pairs(value)
    elif isinstance(node, list):
        for item in node:
            yield from _pairs(item)


def _advertised():
    return {t.name: t.input_schema for t in asyncio.run(server.mcp.list_tools())}


def _registered():
    return {t.name: t.input_schema for t in asyncio.run(MCPServer.list_tools(server.mcp))}


def _sample(schema: dict, defs: dict) -> Any:
    if "$ref" in schema:
        return _sample(defs[schema["$ref"].rsplit("/", 1)[1]], defs)
    if "enum" in schema:
        return schema["enum"][0]
    if "const" in schema:
        return schema["const"]
    if "anyOf" in schema:
        return _sample(next(b for b in schema["anyOf"] if b.get("type") != "null"), defs)
    kind = schema.get("type")
    if kind == "object":
        return {k: _sample(schema["properties"][k], defs) for k in schema.get("required", [])}
    return {"string": "x", "integer": 1, "number": 1.0, "boolean": True, "array": []}.get(kind)


@pytest.fixture
def fake_bridge(monkeypatch):
    calls = []

    def call(cmd, args, timeout=None):
        calls.append((cmd, args))
        return {}

    monkeypatch.setattr(server._client, "call", call)
    return calls


def test_input_schemas_have_no_titles_or_null_defaults():
    found = [key for schema in _advertised().values() for key, value in _pairs(schema)
             if (key == "title" and isinstance(value, str)) or (key == "default" and value is None)]
    assert found == []


def test_required_and_non_null_defaults_are_kept():
    advertised, registered = _advertised(), _registered()
    assert advertised.keys() == registered.keys()
    for name, schema in registered.items():
        kept = advertised[name]
        assert [v for k, v in _pairs(kept) if k == "required"] == [v for k, v in _pairs(schema) if k == "required"], name
        assert [v for k, v in _pairs(kept) if k == "default" and v is not None] == \
            [v for k, v in _pairs(schema) if k == "default" and v is not None], name


@pytest.mark.parametrize("name", sorted(_registered()))
def test_tool_still_validates_arguments(name, fake_bridge):
    schema = _registered()[name]
    required = schema.get("required", [])
    props = schema.get("properties", {})
    defs = schema.get("$defs", {})

    if required:
        with pytest.raises(ToolError, match="validation error"):
            asyncio.run(server.mcp.call_tool(name, {}))
        bad = {required[0]: object()}
        with pytest.raises(ToolError, match="validation error"):
            asyncio.run(server.mcp.call_tool(name, bad))

    valid = {k: _sample(props[k], defs) for k in required}
    try:
        asyncio.run(server.mcp.call_tool(name, valid))
    except ToolError as e:
        assert "validation error" not in str(e), str(e)
