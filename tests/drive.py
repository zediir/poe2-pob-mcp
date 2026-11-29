"""Drive the bridge directly: python tests/drive.py <cmd> ['<json args>'].

Uses the same client as the MCP host (token, framing, error codes). Auto-launch is off."""

import json
import os
import sys
import time

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "host"))
os.environ.setdefault("POB_MCP_AUTOLAUNCH", "0")

from pob_mcp.client import BridgeClient, BridgeError  # noqa: E402

cmd = sys.argv[1]
# Args as JSON on argv, or "-" to read JSON from stdin (PowerShell 5.1 mangles quotes in native args)
raw = sys.argv[2] if len(sys.argv) > 2 else "{}"
args = json.loads((sys.stdin.buffer.read().decode("utf-8-sig") if raw == "-" else raw).strip() or "{}")
for key, value in list(args.items()):
    if isinstance(value, str) and value.startswith("@"):
        with open(value[1:], encoding="utf-8") as f:
            args[key] = f.read()

t = time.perf_counter()
try:
    result = BridgeClient().call(cmd, args)
    print(json.dumps(result, indent=1, ensure_ascii=False))
except BridgeError as e:
    print(f"ERROR [{e.code}] {e}")
print(f"({(time.perf_counter() - t) * 1000:.0f} ms)", file=sys.stderr)
