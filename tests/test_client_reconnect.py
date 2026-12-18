import json
import socket
import sys
import threading
import time
from pathlib import Path

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "host"))

from pob_mcp import client  # noqa: E402


class FakeBridge:
    def __init__(self, connections):
        self.connections = list(connections)
        self.listener = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        self.listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self.listener.bind(("127.0.0.1", 0))
        self.listener.listen(8)
        self.port = self.listener.getsockname()[1]
        self.accepted = 0
        threading.Thread(target=self._serve, daemon=True).start()

    def _serve(self):
        while self.connections:
            try:
                conn, _ = self.listener.accept()
            except OSError:
                return
            self.accepted += 1
            actions = self.connections.pop(0)
            with conn:
                buf = b""
                for action in actions:
                    while b"\n" not in buf:
                        chunk = conn.recv(4096)
                        if not chunk:
                            break
                        buf += chunk
                    if b"\n" not in buf:
                        break
                    line, buf = buf.split(b"\n", 1)
                    if action == "drop":
                        break
                    req = json.loads(line)
                    conn.sendall(json.dumps({"id": req["id"], "ok": True, "result": {"pong": True}}).encode() + b"\n")

    def close(self):
        self.listener.close()


@pytest.fixture
def bridge(monkeypatch):
    monkeypatch.setattr(client, "read_token", lambda: "test-token")
    monkeypatch.setenv("POB_MCP_AUTOLAUNCH", "0")
    fakes = []

    def start(connections):
        fake = FakeBridge(connections)
        fakes.append(fake)
        monkeypatch.setattr(client, "PORT", fake.port)
        return fake

    yield start
    for fake in fakes:
        fake.close()


def test_call_after_bridge_closed_connection_reconnects(bridge):
    fake = bridge([["reply"], ["reply"]])
    c = client.BridgeClient()
    assert c.call("ping")["pong"] is True
    time.sleep(0.1)
    assert c.call("ping")["pong"] is True
    assert fake.accepted == 2


def test_request_sent_without_reply_raises_disconnected_without_resend(bridge):
    fake = bridge([["reply", "drop"]])
    c = client.BridgeClient()
    assert c.call("ping")["pong"] is True
    with pytest.raises(client.BridgeError) as err:
        c.call("ping")
    assert err.value.code == "DISCONNECTED"
    assert fake.accepted == 1
