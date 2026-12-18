"""List limit caps, offline: the real host over stdio against a fake bridge on a local port.

Run: host/.venv/bin/python -m pytest tests/test_limits.py
"""

import asyncio
import json
import os
import socketserver
import sys
import threading

import pytest

HOST_DIR = os.path.join(os.path.dirname(__file__), "..", "host")

# tool, extra required args, limit default, limit cap
CASES = [
    ("build_list", {}, 50, 100),
    ("tree_search", {"query": "life"}, 15, 50),
    ("stats_search", {"pattern": "Life"}, 100, 200),
    ("config_list", {}, 80, 200),
    ("anoint_rank", {}, 15, 50),
]


class FakeBridge(socketserver.ThreadingTCPServer):
    allow_reuse_address = True
    daemon_threads = True

    def __init__(self, token):
        super().__init__(("127.0.0.1", 0), _Handler)
        self.token = token
        self.received = []


class _Handler(socketserver.StreamRequestHandler):
    def handle(self):
        for raw in self.rfile:
            req = json.loads(raw)
            if req.get("token") != self.server.token:
                reply = {"id": req.get("id"), "ok": False, "code": "UNAUTHORIZED", "error": "bad token"}
            else:
                self.server.received.append((req["cmd"], req.get("args", {})))
                reply = {"id": req.get("id"), "ok": True, "result": {}}
            self.wfile.write(json.dumps(reply).encode() + b"\n")
            self.wfile.flush()


@pytest.fixture
def bridge(tmp_path):
    token = "test-token"
    data = tmp_path / "appdata" / "pob-mcp"
    data.mkdir(parents=True)
    (data / "token").write_text(token, encoding="ascii")
    server = FakeBridge(token)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    yield server, str(tmp_path / "appdata")
    server.shutdown()
    server.server_close()


def run_host(port, appdata, action):
    """Run action(client) against a host process talking to the fake bridge on `port`."""
    from mcp import StdioServerParameters
    from mcp.client.client import Client

    env = {**os.environ, "POB_MCP_PORT": str(port), "POB_MCP_AUTOLAUNCH": "0", "APPDATA": appdata}
    params = StdioServerParameters(command=sys.executable, args=["-m", "pob_mcp"],
                                   cwd=os.path.abspath(HOST_DIR), env=env)

    async def main():
        async with Client(params) as client:
            return await action(client)

    return asyncio.run(main())


@pytest.fixture
def run(bridge):
    server, appdata = bridge
    port = server.server_address[1]
    return lambda action: run_host(port, appdata, action)


@pytest.mark.parametrize("tool,required,default,cap", CASES)
def test_schema_has_default_and_cap(run, tool, required, default, cap):
    async def action(client):
        tools = (await client.list_tools()).tools
        return next(t for t in tools if t.name == tool).input_schema

    schema = run(action)
    limit = schema["properties"]["limit"]
    assert limit.get("maximum") == cap, limit
    assert limit.get("default") == default, limit


@pytest.mark.parametrize("tool,required,default,cap", CASES)
def test_limit_above_cap_is_rejected_before_bridge(bridge, run, tool, required, default, cap):
    server, _ = bridge

    async def action(client):
        return await client.call_tool(tool, {**required, "limit": cap + 1})

    result = run(action)
    assert result.is_error
    assert not any(cmd == tool for cmd, _ in server.received), server.received


@pytest.mark.parametrize("tool,required,default,cap", CASES)
def test_limit_at_cap_reaches_bridge(bridge, run, tool, required, default, cap):
    server, _ = bridge

    async def action(client):
        return await client.call_tool(tool, {**required, "limit": cap})

    run(action)
    forwarded = [args for cmd, args in server.received if cmd == tool]
    assert forwarded and forwarded[0]["limit"] == cap, server.received
