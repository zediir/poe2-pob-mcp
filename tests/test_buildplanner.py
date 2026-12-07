"""build_export_game: Path of Exile 2 Build Planner files, tested through the real MCP host against a TEST PoB
(POB_MCP_PORT, default 49101). Files go to a temporary folder via POB_MCP_BUILDPLANNER_DIR, never the real game
folder. Run:
    $env:POB_MCP_PORT="49101"; host\\.venv\\Scripts\\python.exe tests\\test_buildplanner.py
"""

import asyncio
import json
import os
import re
import sys
import tempfile
from pathlib import Path

os.environ.setdefault("POB_MCP_PORT", "49101")
os.environ.setdefault("POB_MCP_AUTOLAUNCH", "0")
OUT = Path(tempfile.mkdtemp(prefix="pob-mcp-buildplanner-"))
os.environ["POB_MCP_BUILDPLANNER_DIR"] = str(OUT)
sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "host"))

from mcp import StdioServerParameters  # noqa: E402
from mcp.client.client import Client  # noqa: E402

from pob_mcp.buildplanner import file_stem  # noqa: E402
from pob_mcp.client import BridgeClient  # noqa: E402

FIXTURES = os.path.join(os.path.dirname(__file__), "fixtures")
HOST = StdioServerParameters(command=sys.executable, args=["-m", "pob_mcp"],
                             cwd=os.path.join(os.path.dirname(__file__), "..", "host"), env={**os.environ})
failures = []


def check(name, cond, detail=""):
    print(("PASS " if cond else "FAIL ") + name + (f"  ({detail})" if detail and not cond else ""))
    if not cond:
        failures.append(name)


def setup_build():
    c = BridgeClient()
    c.call("build_new", {"name": "planner test", "onUnsaved": "discard"})
    c.call("build_set", {"class": "Warrior", "ascendancy": "Titan"})
    c.call("skill_group_add", {"gems": [{"name": "Shockwave Totem", "level": 12}, {"name": "Heft"}], "makeMain": True})
    with open(os.path.join(FIXTURES, "planned_gear.txt"), encoding="utf-8") as f:
        c.call("item_add", {"text": f.read()})
    c.call("tree_path_to", {"node": "Heavy Buffer"})
    # Put Heavy Buffer (27491) on weapon set 2; no tool sets weapon-set passives, so edit the XML
    xml = c.call("build_export", {"format": "xml"})["xml"]
    xml = xml.replace("<Sockets", '<WeaponSet2 nodes="27491"/><Sockets', 1)
    c.call("build_import", {"xml": xml, "name": "planner test", "onUnsaved": "discard"})


def setup_stages(second_title):
    """Two trees: "Lvl 1-10" without Heavy Buffer and a second one with it; the one skill and item set serve both."""
    c = BridgeClient()
    xml = c.call("build_export", {"format": "xml"})["xml"]
    spec = re.search(r"<Spec .*?</Spec>", xml, re.S).group(0)
    early = re.sub(r"<WeaponSet2 [^>]*/>", "", spec)
    early = re.sub(r'(\snodes=")([^"]*)"', lambda m: m.group(1) + ",".join(
        n for n in m.group(2).split(",") if n != "27491") + '"', early, count=1)
    early = re.sub(r'\stitle="[^"]*"', "", early).replace("<Spec ", '<Spec title="Lvl 1-10" ', 1)
    late = re.sub(r'\stitle="[^"]*"', "", spec).replace("<Spec ", f'<Spec title="{second_title}" ', 1)
    c.call("build_import", {"xml": xml.replace(spec, early + late), "name": "staged test", "onUnsaved": "discard"})


async def staged_exports():
    setup_stages("A2")
    is_err, res, text = await tool("build_export_game", {"loadout": "*", "overwrite": True})
    written = res.get("written", [])
    check("two loadouts combine into one file", not is_err and len(written) == 1, text[:300])
    stages = written[0].get("stages") if written else None
    check("stages start at the titled levels", stages == [{"loadout": "Lvl 1-10", "levels": [1, 15]},
                                                           {"loadout": "A2", "levels": [16, 100]}], stages)
    data = json.loads((OUT / "staged test.build").read_text(encoding="utf-8"))
    later = [p for p in data["passives"] if isinstance(p, dict) and p.get("level_interval") == [16, 100]]
    check("a passive added in the second tree is for levels 16-100",
          any(p.get("weapon_set") == 2 for p in later), data["passives"][:5])
    always = [p for p in data["passives"] if isinstance(p, str) or "level_interval" not in p]
    check("passives in every tree have no level range", len(always) > 10, len(always))
    check("a skill used in every stage has no level range",
          any(isinstance(s, dict) and "level_interval" not in s for s in data["skills"]), data["skills"])
    check("combined file matches the schema", valid_build(data), json.dumps(data)[:300])

    is_err, res, text = await tool("build_export_game", {"loadout": "*", "separate": True, "overwrite": True})
    check("separate=true writes one file per loadout", not is_err and
          (OUT / "staged test - Lvl 1-10.build").exists() and (OUT / "staged test - A2.build").exists(), text[:300])

    setup_stages("Boss practice")
    is_err, _, text = await tool("build_export_game", {"loadout": "*", "overwrite": True})
    check("a title without a level fails with LEVELS_NEEDED", is_err and "LEVELS_NEEDED" in text
          and "Boss practice" in text, text[:300])
    is_err, res, text = await tool("build_export_game", {"overwrite": True, "stages": [
        {"loadout": "Lvl 1-10", "level": 1}, {"loadout": "boss practice", "level": 40}]})
    stages = res.get("written", [{}])[0].get("stages")
    check("stages sets the levels", not is_err and stages and stages[1]["levels"] == [40, 100], text[:300])


async def tool(name, args):
    async with Client(HOST) as c:
        res = await c.call_tool(name, args)
        text = " ".join(getattr(part, "text", "") for part in (res.content or []))
        return res.is_error, (res.structured_content or {}), text


def valid_build(data):
    """The Build Planner schema (Version 1): the fields and the id shapes."""
    allowed = {"name", "author", "link", "description", "ascendancy", "passives", "skills", "inventory_slots"}
    if set(data) - allowed or not isinstance(data.get("name"), str):
        return False
    for p in data.get("passives", []):
        if isinstance(p, dict):
            if not isinstance(p.get("id"), str) or set(p) - {"id", "level_interval", "weapon_set", "additional_text"}:
                return False
            if "weapon_set" in p and p["weapon_set"] not in (0, 1, 2):
                return False
        elif not isinstance(p, str):
            return False
    for s in data.get("skills", []):
        sid = s if isinstance(s, str) else s.get("id")
        if not isinstance(sid, str) or not sid.startswith("Metadata/Items/Gem"):
            return False
    for slot in data.get("inventory_slots", []):
        if not isinstance(slot.get("inventory_id"), str):
            return False
    return True


async def main():
    setup_build()

    is_err, res, text = await tool("build_export_game", {"author": "tester", "description": "Test <b>{build}"})
    check("export succeeds", not is_err, text[:300])
    files = list(OUT.glob("*.build"))
    check("one .build file written to the BuildPlanner folder", [f.name for f in files] == ["planner test.build"],
          [f.name for f in files])
    data = json.loads(files[0].read_text(encoding="utf-8")) if files else {}
    check("file matches the Build Planner schema", valid_build(data), json.dumps(data)[:300])
    check("ascendancy is the game id", data.get("ascendancy") == "Warrior1", data.get("ascendancy"))
    check("author and description kept", data.get("author") == "tester" and data.get("description") == "Test <b>{build}")
    passives = data.get("passives", [])
    ids = [p if isinstance(p, str) else p["id"] for p in passives]
    check("passives are PassiveSkills ids", ids and all(re.fullmatch(r"[A-Za-z0-9_]+", i) for i in ids), ids[:5])
    check("weapon-set passive marked", any(isinstance(p, dict) and p.get("weapon_set") == 2 for p in passives))
    check("attribute choice on hover", any(isinstance(p, dict) and "Strength" in p.get("additional_text", "") for p in passives))
    skills = data.get("skills", [])
    main_skill = next((s for s in skills if isinstance(s, dict) and s["id"].endswith("SkillGemShockwaveTotem")), {})
    check("skill with its support", any(str(s).endswith("SupportGemHeft") for s in main_skill.get("support_skills", [])), skills)
    slots = {s["inventory_id"]: s for s in data.get("inventory_slots", [])}
    check("gear slots use inventory ids", {"Weapon1", "BodyArmour1", "Ring1"} <= set(slots), list(slots))
    check("item text names the item", "Doom Knell" in slots.get("Weapon1", {}).get("additional_text", ""))
    check("result reports the file", res.get("written") and res["written"][0]["file"].endswith("planner test.build"), res)

    is_err, _, text = await tool("build_export_game", {})
    check("second export without overwrite fails with FILE_EXISTS", is_err and "FILE_EXISTS" in text, text[:200])
    is_err, res, text = await tool("build_export_game", {"overwrite": True, "parts": ["passives", "skills"],
                                                         "notes": False})
    data = json.loads((OUT / "planner test.build").read_text(encoding="utf-8"))
    check("overwrite replaces the file", not is_err and res["written"][0]["replaced"], text[:200])
    check("parts without gear leaves gear out", "inventory_slots" not in data and data.get("passives")
          and data.get("skills"), list(data))
    is_err, res, text = await tool("build_export_game", {"overwrite": True, "parts": ["gear"]})
    data = json.loads((OUT / "planner test.build").read_text(encoding="utf-8"))
    check("parts=['gear'] writes only gear", not is_err and set(data) == {"name", "inventory_slots"}, list(data))
    is_err, _, text = await tool("build_export_game", {"overwrite": True, "parts": []})
    check("empty parts is refused", is_err and "BAD_ARGS" in text, text[:200])

    is_err, res, text = await tool("build_export_game", {"loadout": "*", "name": "Loadouts"})
    check("loadout='*' with one loadout writes one plain file", not is_err and (OUT / "Loadouts.build").exists(), text[:300])

    await staged_exports()

    is_err, _, text = await tool("build_export_game", {"loadout": "no such loadout"})
    check("unknown loadout fails with NOT_FOUND", is_err and "NOT_FOUND" in text, text[:200])

    is_err, res, text = await tool("build_export_game", {"name": "../../escape", "overwrite": True})
    written = res.get("written", [{}])[0].get("file", "")
    check("names can't leave the folder", not is_err and Path(written).parent == OUT, written)

    check("file_stem strips reserved names", file_stem("CON") == "_CON" and file_stem(' a/b:c. ') == "a-b-c")

    for f in OUT.iterdir():
        f.unlink()
    OUT.rmdir()
    print(f"\n{len(failures)} failure(s)" if failures else "\nall checks passed")
    sys.exit(1 if failures else 0)


asyncio.run(main())
