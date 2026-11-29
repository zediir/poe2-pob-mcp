"""Live "state truthfulness" checks against a TEST PoB running the bridge (POB_MCP_PORT, default 49101).

Each check asserts that edits really move stats and that read-only tools leave the build untouched.
Creates its own fresh build (discarding whatever is open in the test PoB). Run:
    $env:POB_MCP_PORT="49101"; host\.venv\Scripts\python.exe tests\test_live.py
"""

import os
import sys

os.environ.setdefault("POB_MCP_PORT", "49101")
os.environ.setdefault("POB_MCP_AUTOLAUNCH", "0")
sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "host"))

from pob_mcp.client import BridgeClient, BridgeError  # noqa: E402

FIXTURES = os.path.join(os.path.dirname(__file__), "fixtures")
c = BridgeClient()
failures = []


def check(name, cond, detail=""):
    print(("PASS " if cond else "FAIL ") + name + (f"  ({detail})" if detail and not cond else ""))
    if not cond:
        failures.append(name)


def points():
    return c.call("tree_get")["pointsUsed"]


def fixture(name):
    with open(os.path.join(FIXTURES, name), encoding="utf-8") as f:
        return f.read()


# A fresh build, so nothing depends on files a dev-mode PoB may have autosaved
c.call("build_new", {"name": "test_live", "onUnsaved": "discard"})
c.call("build_set", {"class": "Warrior", "ascendancy": "Titan"})
c.call("skill_group_add", {"gems": [{"name": "Shockwave Totem", "level": 12}], "makeMain": True})
c.call("item_add", {"text": fixture("planned_gear.txt")})
base_points = points()
base_life = c.call("stats_get", {"names": ["Life"]})["values"]["Life"]
base_unsaved = c.call("state")["build"]["unsaved"]

# Read-only tools must not change the build
r = c.call("build_simulate", {"addNodes": ["Refocus"]})
check("build_simulate reports a change", bool(r["changes"]), r)
check("build_simulate leaves the tree alone", points() == base_points)
c.call("affix_rank", {"focus": "defence"})
c.call("build_issues", {"act": 3, "level": 33})
check("analysis leaves the tree alone", points() == base_points)
check("analysis leaves Life alone", c.call("stats_get", {"names": ["Life"]})["values"]["Life"] == base_life)
check("analysis leaves the unsaved flag alone", c.call("state")["build"]["unsaved"] == base_unsaved)

# Affix rank: +Life must be worth EHP
w = c.call("affix_rank", {"focus": "defence"})
life_rows = [row for row in w["ranked"] if row["affix"] == "+# to maximum Life"]
check("affix_rank: +Life is worth EHP", bool(life_rows) and life_rows[0]["ehpPct"] > 0, w.get("ranked", [])[:3])

# Unsupported lines are reported
p = c.call("item_parse", {"text": fixture("unsupported_item.txt")})
check("unreadable item lines are flagged", p.get("unsupportedLineCount", 0) >= 1, p)

# Edits really move stats, and undo through snapshots
c.call("snapshot_create", {"name": "test_live start"})
r = c.call("tree_path_to", {"node": "Refocus"})
check("tree_path_to spends points", points() > base_points)
check("tree_path_to reports changes", bool(r["changes"]))
c.call("snapshot_restore", {"name": "test_live start"})
check("snapshot_restore puts the tree back", points() == base_points)

# tree_allocate: preview leaves the tree alone; a real allocation spends points and reports them
pv = c.call("tree_allocate", {"nodes": ["Refocus"], "preview": True})
check("tree_allocate preview reports a cost", pv.get("pointsSpent", 0) > 0, pv)
check("tree_allocate preview leaves the tree alone", points() == base_points)
c.call("snapshot_create", {"name": "test_live allocate"})
al = c.call("tree_allocate", {"nodes": ["Refocus"]})
check("tree_allocate spends the previewed points", points() - base_points == pv.get("pointsSpent"), al)
c.call("snapshot_restore", {"name": "test_live allocate"})

# Atomic batch rolls back on failure
try:
    c.call("build_edit_batch", {"ops": [{"cmd": "tree_path_to", "args": {"node": "Refocus"}},
                             {"cmd": "config_set", "args": {"values": {"noSuchOption": True}}}]})
    check("failing batch raises", False)
except BridgeError as e:
    check("failing batch raises BATCH_FAILED", e.code == "BATCH_FAILED", e)
check("failing batch leaves the tree as before", points() == base_points)

# Build code round trip
code = c.call("build_export")["code"]
c.call("build_import", {"code": code, "name": "test_live roundtrip", "onUnsaved": "discard"})
check("build code round trip keeps the tree", points() == base_points)

print(f"\n{len(failures)} failure(s)" if failures else "\nall checks passed")
sys.exit(1 if failures else 0)
