"""Tool results carry compact JSON text and the full structuredContent. Offline: the bridge is faked in-process."""

import asyncio
import json
import os
import sys
from pathlib import Path

import pytest

os.environ.setdefault("POB_MCP_AUTOLAUNCH", "0")
sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "host"))

from pob_mcp import server  # noqa: E402


def _nodes(n):
    return [{"id": i, "name": f"Node {i}", "type": "Normal", "allocated": i % 2 == 0,
             "stats": ["+10 to Strength", "+5% to Fire Resistance"]} for i in range(n)]


CASES = {
    "pob_state": ("state", {}, {"pob": {"version": "0.23.1"}, "screen": "build", "build": {
        "name": "Test build", "file": "C:/Users/x/Builds/test.xml", "class": "Witch", "level": 90, "unsaved": False}}),
    "build_list": ("build_list", {}, {"builds": [{"name": f"Build {i}", "folder": "Totems", "class": "Ranger",
                                                  "ascendancy": "Deadeye", "skills": ["Ice Shot", "Frost Bomb"]}
                                                 for i in range(20)]}),
    "tree_search": ("tree_search", {"query": "strength"}, {"matches": _nodes(20), "count": 20}),
}


@pytest.fixture
def fake_bridge(monkeypatch):
    replies = {}

    def call(cmd, args=None, timeout=120.0):
        return replies[cmd]

    monkeypatch.setattr(server._client, "call", call)
    return replies


def _call(name, args=None):
    return asyncio.run(server.mcp.call_tool(name, args or {}))


@pytest.mark.parametrize("tool", sorted(CASES))
def test_text_is_compact_and_structured_content_is_the_dict(fake_bridge, tool):
    cmd, args, payload = CASES[tool]
    fake_bridge[cmd] = payload

    result = _call(tool, args)

    text = result.content[0].text
    assert "\n" not in text
    assert json.loads(text) == payload
    assert len(text) <= 0.87 * len(json.dumps(payload, indent=2))
    assert result.structured_content == payload
