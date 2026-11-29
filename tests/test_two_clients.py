"""Two clients at once: one holds its connection open (like an idle Claude session) while another makes calls.
Run against a TEST PoB:  $env:POB_MCP_PORT="49101"; host\.venv\Scripts\python.exe tests\test_two_clients.py"""

import os
import sys
import threading
import time

os.environ.setdefault("POB_MCP_PORT", "49101")
os.environ.setdefault("POB_MCP_AUTOLAUNCH", "0")
sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "host"))
from pob_mcp.client import BridgeClient  # noqa: E402

a, b = BridgeClient(), BridgeClient()
a.call("ping")  # a's connection now stays open and idle
t = time.perf_counter()
r = b.call("ping", timeout=10)
print("second client answered while the first held its connection:", bool(r.get("pong")), f"{(time.perf_counter() - t) * 1000:.0f} ms")

# Both busy at the same time
results = []
def worker(client, n):
    for _ in range(n):
        results.append(client.call("state", timeout=20)["mode"])
threads = [threading.Thread(target=worker, args=(c, 10)) for c in (a, b)]
for th in threads: th.start()
for th in threads: th.join()
print("interleaved calls:", len(results), "all ok:", all(m == "BUILD" for m in results))
sys.exit(0 if r.get("pong") and len(results) == 20 else 1)
