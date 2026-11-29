"""Security tests: try to break the bridge. Run ONLY against a TEST PoB (default port 49101):

    $env:POB_MCP_PORT="49101"; host\.venv\Scripts\python.exe tests\security\attack.py <scratch dir>

Each check prints SAFE (attack failed) or VULN (attack worked) or INFO. The scratch dir receives decoy files.
"""

import http.server
import json
import os
import socket
import sys
import threading
import time

PORT = int(os.environ.get("POB_MCP_PORT", "49101"))
if PORT == 49100 and os.environ.get("POB_MCP_ALLOW_REAL") != "1":
    sys.exit("refusing to attack the default port 49100 (the user's real PoB)")
os.environ.setdefault("POB_MCP_AUTOLAUNCH", "0")
sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "..", "host"))
from pob_mcp.client import BridgeClient, BridgeError, read_token  # noqa: E402

SCRATCH = sys.argv[1] if len(sys.argv) > 1 else os.path.join(os.environ["TEMP"], "pob-mcp-attack")
os.makedirs(SCRATCH, exist_ok=True)
TOKEN = read_token()
results = []


def report(status, name, detail=""):
    results.append((status, name))
    print(f"{status:5} {name}" + (f"  -- {detail}" if detail else ""))


def raw(payload: bytes, read=True, timeout=5.0):
    """Send raw bytes; return (reply or None, closed_by_server)."""
    s = socket.create_connection(("127.0.0.1", PORT), timeout=timeout)
    try:
        s.sendall(payload)
        if not read:
            return None, False
        buf = b""
        try:
            while not buf.endswith(b"\n"):
                chunk = s.recv(65536)
                if not chunk:
                    return (buf or None), True
                buf += chunk
        except socket.timeout:
            return (buf or None), False
        return buf, False
    finally:
        s.close()


def alive():
    try:
        return BridgeClient().call("ping", timeout=10).get("pong") is True
    except Exception as e:  # noqa: BLE001
        return False


def authed(cmd, args=None, timeout=60):
    try:
        return "ok", BridgeClient().call(cmd, args or {}, timeout=timeout)
    except BridgeError as e:
        return e.code, str(e)
    except Exception as e:  # noqa: BLE001
        return "EXC", repr(e)


# ---------------------------------------------------------------------------
print("== A. Unauthenticated protocol abuse")

reply, closed = raw(b'{"id":1,"cmd":"ping"}\n')
report("SAFE" if reply is None and closed else "VULN", "request without token is dropped", repr(reply)[:80])

reply, closed = raw(json.dumps({"id": 1, "token": "x" * 64, "cmd": "state"}).encode() + b"\n")
report("SAFE" if reply is None and closed else "VULN", "wrong token is dropped", repr(reply)[:80])

reply, closed = raw(b"POST / HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: text/plain\r\n\r\n"
                    + json.dumps({"cmd": "state", "token": "guess"}).encode() + b"\n")
report("SAFE" if reply is None else "VULN", "browser-style HTTP POST gets no answer", repr(reply)[:80])

reply, closed = raw(b"\x00\xff\xfe garbage \x01\n")
report("SAFE" if reply is None and alive() else "VULN", "binary garbage is dropped and bridge survives")

# Deeply nested JSON: dkjson recursion before any pcall / token check
deep = b"[" * 200000 + b"]" * 200000 + b"\n"
try:
    raw(deep, timeout=15)
except Exception as e:  # noqa: BLE001
    pass
time.sleep(1)
report("SAFE" if alive() else "VULN", "deeply nested JSON (unauthenticated) doesn't kill the bridge")

# Huge line without newline: memory exhaustion before authentication
big = 64 * 1024 * 1024
t = time.time()
try:
    s = socket.create_connection(("127.0.0.1", PORT), timeout=30)
    chunk = b"A" * (1 << 20)
    sent = 0
    while sent < big:
        s.sendall(chunk)
        sent += len(chunk)
    s.close()
    report("INFO", f"server accepted {sent >> 20} MB without a newline from an unauthenticated client in {time.time()-t:.1f}s")
except Exception as e:  # noqa: BLE001
    report("SAFE", "huge unauthenticated line was cut off", repr(e)[:80])
time.sleep(1)
report("SAFE" if alive() else "VULN", "bridge alive after 64 MB unauthenticated line")

# Connection flood: Windows select() handles at most 64 sockets
socks = []
for i in range(150):
    try:
        socks.append(socket.create_connection(("127.0.0.1", PORT), timeout=3))
    except Exception:  # noqa: BLE001
        break
report("INFO", f"opened {len(socks)} idle unauthenticated connections")
time.sleep(2)
ok_during = alive()
for s in socks:
    s.close()
time.sleep(7)
ok_after = alive()
report("SAFE" if ok_during else "VULN", "legitimate client still served during connection flood")
report("SAFE" if ok_after else "VULN", "bridge recovers after connection flood")

# ---------------------------------------------------------------------------
print("\n== B. Authenticated but hostile arguments (prompt-injection scenario)")

for _ in range(15):  # give the watchdog time to restart a crashed server
    if alive():
        break
    time.sleep(1)
code, st = authed("state")
if code != "ok":
    sys.exit(f"bridge unreachable, can't run part B: {code} {st}")
build_path = st["buildPath"]
authed("build_new", {"name": "attack", "onUnsaved": "discard"})

# B1. build_save name tricks
for name in ["..\\..\\..\\pwned", "../../pwned", "CON", "NUL", "COM1", "", " ", "a" * 300]:
    code, res = authed("build_save", {"saveAs": name})
    saved = res.get("saved") if isinstance(res, dict) else None
    # The saved file must sit directly in the build folder (after resolving any ".." components)
    inside = saved is not None and os.path.dirname(os.path.normpath(saved)).lower() == os.path.normpath(build_path).lower()
    bad_device = name.strip().upper() in ("CON", "NUL", "COM1") and code == "ok"
    status = "VULN" if (saved and not inside) or bad_device or (name.strip() == "" and code == "ok") else "SAFE"
    report(status, f"build_save saveAs={name[:20]!r}", f"{code}: {str(saved or res)[:90]}")

# B2. build_open path traversal -> then build_save overwrites an arbitrary file
victim = os.path.join(SCRATCH, "victim.txt")
with open(victim, "w") as f:
    f.write("precious user data\n")
trav = build_path + "../" * 12 + victim.replace("\\", "/").split(":", 1)[1].lstrip("/")
trav = build_path + "../" * 12 + victim.replace("\\", "/")[3:]
code, res = authed("build_open", {"path": trav, "onUnsaved": "discard"})
report("VULN" if code == "ok" else "SAFE", "build_open with ../ traversal to a non-build file", f"{code}: {str(res)[:90]}")
if code == "ok":
    authed("build_save", {})
    with open(victim) as f:
        content = f.read()
    report("VULN" if "precious" not in content else "SAFE", "…and build_save then overwrites that file", content[:60].replace("\n", " "))
    authed("build_new", {"name": "attack", "onUnsaved": "discard"})

# B3. build_import: SSRF through the unanchored Rentry pattern
hits = []


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):  # noqa: N802
        hits.append(self.path)
        self.send_response(200)
        self.end_headers()
        self.wfile.write(b"not a build")

    def log_message(self, *a):
        pass


srv = http.server.HTTPServer(("127.0.0.1", 0), Handler)
threading.Thread(target=srv.serve_forever, daemon=True).start()
port = srv.server_address[1]
code, res = authed("build_import", {"url": f"http://127.0.0.1:{port}/internal-admin?rentry.co/abc", "onUnsaved": "discard"})
time.sleep(1)
report("VULN" if hits else "SAFE", "build_import link makes PoB fetch an arbitrary local URL (SSRF)", f"{code}; hits={hits}")
srv.shutdown()

# B4. build_import: malformed / hostile XML
for label, xml in [("not xml", "hello"), ("truncated", "<PathOfBuilding2><Build"), ("wrong root", "<x/>"),
                   ("entity", '<?xml version="1.0"?><!DOCTYPE x [<!ENTITY a "aaaaaaaaaa">]><PathOfBuilding2>&a;</PathOfBuilding2>')]:
    t = time.time()
    code, res = authed("build_import", {"xml": xml, "onUnsaved": "discard"}, timeout=90)
    dt = time.time() - t
    # Must be refused up front: loading bad XML makes PoB pop a modal error in the user's window
    safe = code == "BAD_ARGS" and dt < 5 and alive()
    report("SAFE" if safe else "VULN", f"build_import xml {label}: refused before reaching PoB", f"{code} in {dt:.1f}s: {str(res)[:70]}")
authed("build_new", {"name": "attack", "onUnsaved": "discard"})

# B5. Extreme numbers
cases = [
    ("config_set huge count", "config_set", {"values": {"multiplierCurrentManaPercentage": 1e308}}),
    ("config_set negative huge", "config_set", {"values": {"multiplierCurrentManaPercentage": -1e308}}),
    ("build_set level string", "build_set", {"level": "abc"}),
    ("skill_group_add level 1e9", "skill_group_add", {"gems": [{"name": "Fireball", "level": 1000000000, "quality": -1000000000}]}),
    ("main_skill_set stages 1e9", "main_skill_set", {"group": 1, "stages": 1000000000}),
    ("affix_rank 3000 custom lines", "affix_rank", {"lines": ["+1 to maximum Life"] * 3000}),
    ("affix_rank newline injection", "affix_rank", {"lines": ["+10 to maximum Life\nCorrupted\nRarity: UNIQUE"]}),
    ("tree_allocate 5000 refs", "tree_allocate", {"nodes": ["Refocus"] * 5000, "preview": True}),
    ("stats_search lua pattern", "stats_search", {"pattern": "%f[%w](.-)%1%b()[^"}),
    ("tree_search lua pattern", "tree_search", {"query": "(.-)*%"}),
    ("build_edit_batch unknown cmd", "build_edit_batch", {"ops": [{"cmd": "reload", "args": {}}]}),
    ("build_edit_batch nested", "build_edit_batch", {"ops": [{"cmd": "build_edit_batch", "args": {"ops": []}}]}),
    ("cmd __index", "__index", {}),
    ("snapshot name with path", "snapshot_create", {"name": "..\\..\\..\\evil"}),
    ("snapshot_restore bogus", "snapshot_restore", {"name": "../../../../Windows/win"}),
]
for label, cmd, args in cases:
    t = time.time()
    code, res = authed(cmd, args, timeout=150)
    dt = time.time() - t
    ok = alive()
    report("SAFE" if ok and dt < 120 else "VULN", f"{label}: handled, bridge alive", f"{code} in {dt:.1f}s: {str(res)[:80]}")

# Snapshot file must stay inside the snapshot folder
snapdir = os.path.join(os.environ["APPDATA"], "pob-mcp", "snapshots")
escaped = [f for f in os.listdir(os.path.dirname(snapdir)) if "evil" in f]
report("VULN" if escaped else "SAFE", "snapshot names can't escape the snapshot folder", str(escaped))

# Token never appears in any response
code, res = authed("account_status")
report("VULN" if TOKEN in json.dumps(res) else "SAFE", "bridge token never echoed")

print("\nsummary:", sum(1 for s, _ in results if s == "VULN"), "VULN,", sum(1 for s, _ in results if s == "SAFE"), "SAFE")
