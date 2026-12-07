"""Writing Path of Exile 2 Build Planner files (*.build) where the game reads them.

The game watches `Documents/My Games/Path of Exile 2/BuildPlanner` and lists every valid *.build file in it
(https://www.pathofexile.com/developer/docs/game#buildplanner). Documents is resolved through Windows' known
folder API, so a Documents folder moved to OneDrive or another drive is found too.
POB_MCP_BUILDPLANNER_DIR overrides the folder.
"""

from __future__ import annotations

import json
import os
import re
import sys
from pathlib import Path
from typing import Any

GAME_DIR = Path("My Games") / "Path of Exile 2"
FOLDER_NAME = "BuildPlanner"
MAX_STEM = 120


class BuildPlannerError(Exception):
    def __init__(self, code: str, message: str):
        super().__init__(message)
        self.code = code


def documents_dir() -> Path:
    if sys.platform == "win32":
        import ctypes
        from ctypes import wintypes

        class GUID(ctypes.Structure):
            _fields_ = [("Data1", wintypes.DWORD), ("Data2", wintypes.WORD), ("Data3", wintypes.WORD),
                        ("Data4", wintypes.BYTE * 8)]

        # FOLDERID_Documents {FDD39AD0-238F-46AF-ADB4-6C85480369C7}
        folder_id = GUID(0xFDD39AD0, 0x238F, 0x46AF, (wintypes.BYTE * 8)(*[
            b - 256 if b > 127 else b for b in (0xAD, 0xB4, 0x6C, 0x85, 0x48, 0x03, 0x69, 0xC7)]))
        path_ptr = ctypes.c_wchar_p()
        shell32, ole32 = ctypes.windll.shell32, ctypes.windll.ole32
        if shell32.SHGetKnownFolderPath(ctypes.byref(folder_id), 0, None, ctypes.byref(path_ptr)) == 0:
            try:
                return Path(path_ptr.value)
            finally:
                ole32.CoTaskMemFree(path_ptr)
    return Path.home() / "Documents"


def buildplanner_dir() -> tuple[Path, bool]:
    """The BuildPlanner folder, and whether the game's own folder (My Games/Path of Exile 2) exists."""
    override = os.environ.get("POB_MCP_BUILDPLANNER_DIR")
    if override:
        return Path(override), True
    game_dir = documents_dir() / GAME_DIR
    return game_dir / FOLDER_NAME, game_dir.is_dir()


def file_stem(name: str) -> str:
    """A safe file name for the build: no path separators, reserved characters, control characters or dots at
    the ends, and not a reserved Windows device name."""
    stem = re.sub(r'[\\/:*?"<>|\x00-\x1f]', "-", name).strip().strip(".").strip()
    stem = stem[:MAX_STEM].rstrip(". ") or "Unnamed"
    if re.fullmatch(r"(?i)(con|prn|aux|nul|com\d|lpt\d)", stem):
        stem = "_" + stem
    return stem


def _clean(build: dict[str, Any]) -> dict[str, Any]:
    """Drop empty optional fields; keep the lists as JSON arrays (the bridge's encoder can't tell {} from [])."""
    out: dict[str, Any] = {}
    for key, value in build.items():
        if value is None or value == "":
            continue
        if key in ("passives", "skills", "inventory_slots"):
            value = list(value) if isinstance(value, list) else []
        out[key] = value
    return out


def write_builds(files: list[dict[str, Any]], overwrite: bool) -> dict[str, Any]:
    """Write each bridge export entry as <name>.build into the BuildPlanner folder. All-or-nothing on
    name clashes: if any target exists and overwrite is false, nothing is written."""
    folder, game_found = buildplanner_dir()
    if not game_found:
        raise BuildPlannerError(
            "GAME_FOLDER_NOT_FOUND",
            f"Path of Exile 2's settings folder was not found at {folder.parent}. Start the game once so it creates "
            "it, or set POB_MCP_BUILDPLANNER_DIR to the BuildPlanner folder.")
    targets = []
    seen: set[str] = set()
    for entry in files:
        build = _clean(entry["build"])
        target = folder / (file_stem(build.get("name", "Unnamed")) + ".build")
        key = target.name.lower()
        if key in seen:
            raise BuildPlannerError("NAME_CLASH", f"two loadouts would be written to the same file: {target.name}")
        seen.add(key)
        targets.append((entry, build, target))
    existing = [t.name for _, _, t in targets if t.exists()]
    if existing and not overwrite:
        raise BuildPlannerError(
            "FILE_EXISTS",
            "already in the BuildPlanner folder: " + ", ".join(existing) + ". Pass overwrite=true to replace, "
            "or pick another name.")
    folder.mkdir(parents=True, exist_ok=True)
    written = []
    for entry, build, target in targets:
        text = json.dumps(build, ensure_ascii=False, indent=2) + "\n"
        tmp = target.with_name(target.name + ".tmp")
        tmp.write_text(text, encoding="utf-8", newline="\n")
        os.replace(tmp, target)
        written.append({
            "file": str(target),
            "name": build.get("name"),
            "loadout": entry.get("loadout"),
            "tree": entry.get("tree"),
            "replaced": target.name in existing,
            **({"stages": entry["stages"]} if entry.get("stages") else {}),
            **(entry.get("summary") or {}),
            "warnings": entry.get("warnings") or [],
        })
    return {"folder": str(folder), "written": written}
