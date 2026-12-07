# poe2-pob-mcp

> [!WARNING]
> **This project is fully vibe coded.** All of it, the code, tests and this README, was written by an AI (Claude) from
> conversational instructions, with no line-by-line human review. It works for the author and was tested against a live
> Path of Building, but expect rough edges. Read the code before trusting it, keep backups of builds you care about
> (the `snapshot_*` tools help), and use it at your own risk. Not affiliated with Grinding Gear Games or the Path of
> Building Community fork.

For **Path of Exile 2** only (not PoE1). An MCP server that lets Claude read and edit the build open in your **Path of Building (PoE2)** window.
You can ask things like "path to Refocus", "import the character I last played", or "here is my gear, what should
I look for at act 3?". Changes appear in the PoB window right away, and Ctrl+Z in PoB undoes them.

```
Claude ──stdio/MCP──▶ poe2-pob-mcp host (Python) ──127.0.0.1:49100, JSON lines + token──▶ bridge inside PoB
```

- **Bridge:** a small Lua add-on that runs inside the PoB GUI. It loads PoB's own `Launch.lua` unchanged and adds a localhost-only server. All calculations are PoB's own.
- **Host:** a Python MCP server that Claude starts. It forwards each tool call to the bridge.

Tested with Path of Building Community (PoE2) **0.23.1** on Windows 10.

## Requirements

- Windows 10 or 11
- [Path of Building Community (PoE2)](https://github.com/PathOfBuildingCommunity/PathOfBuilding-PoE2), installed with its installer (default folder: `%APPDATA%\Path of Building Community (PoE2)`)
- Python 3.10 or newer, on `PATH`
- [Claude Code](https://claude.com/claude-code), or another MCP client such as Claude Desktop

## Installation

1. **Get the code:**

   ```powershell
   git clone https://github.com/zediir/poe2-pob-mcp.git
   cd poe2-pob-mcp
   ```

2. **Run the installer** (PowerShell):

   ```powershell
   powershell -ExecutionPolicy Bypass -File .\install.ps1
   ```

   It does four things:
   - **Token:** creates a shared secret in `%APPDATA%\pob-mcp\token`, which the host and the bridge use to recognise each other.
   - **Bridge files:** copies `bridge\PoBMCP.lua` and `bridge\PoBMCP\` into the PoB folder. PoB's own files are not changed.
   - **Shortcuts:** creates **"Path of Building (PoE2) + Claude"** on the Desktop and in the Start Menu.
   - **Host:** creates a Python virtual environment in `host\.venv`, installs the host into it, and prints the command for the next step.

   If PoB is installed somewhere else, pass `-InstallDir "<PoB folder>"`. The folder must contain `Launch.lua`.

3. **Register the server with Claude Code** (use the path the installer printed):

   ```powershell
   claude mcp add --scope user pob -- "<path to poe2-pob-mcp>\host\.venv\Scripts\pob-mcp.exe"
   ```

   For **Claude Desktop**, add this to `%APPDATA%\Claude\claude_desktop_config.json` instead:

   ```json
   {
     "mcpServers": {
       "pob": { "command": "<path to poe2-pob-mcp>\\host\\.venv\\Scripts\\pob-mcp.exe" }
     }
   }
   ```

4. **Start PoB with the "Path of Building (PoE2) + Claude" shortcut,** then restart Claude Code so it picks up the server.

### Starting PoB

- **Always use the "+ Claude" shortcut.** It runs `"Path of Building-PoE2.exe" "<PoB folder>\PoBMCP.lua"`. A PoB started the normal way has no bridge, and Claude can't reach it.
- **If PoB isn't running** when Claude needs it, the host starts it through the shortcut's command.
- **If PoB is running without the bridge,** the host says so instead of opening a second window. Close PoB and start it with the shortcut.

### PoB updates

- **PoB auto-updates leave the bridge alone.** The updater only replaces or deletes files listed in PoB's own manifest, and the bridge files aren't in it.
- **After an update,** PoB restarts through the same script, so the bridge comes back.

### Updating poe2-pob-mcp

```powershell
git pull
powershell -ExecutionPolicy Bypass -File .\install.ps1 -NoShortcut
```

Then restart PoB, and restart Claude Code if the tool list changed.

### Uninstalling

```powershell
claude mcp remove pob -s user
Remove-Item "$env:APPDATA\Path of Building Community (PoE2)\PoBMCP.lua"
Remove-Item -Recurse "$env:APPDATA\Path of Building Community (PoE2)\PoBMCP"
Remove-Item "$([Environment]::GetFolderPath('Desktop'))\Path of Building (PoE2) + Claude.lnk"
Remove-Item "$([Environment]::GetFolderPath('StartMenu'))\Programs\Path of Building (PoE2) + Claude.lnk"
Remove-Item -Recurse "$env:APPDATA\pob-mcp"   # token, log, snapshots
```

## Using it

Some examples of what to ask Claude:

- "Path to Refocus." Allocates the shortest path in the open tree.
- "Here is my current gear: [paste items copied in game with Ctrl+C]. Open my totems build and tell me what I need to find; I just got to act 3."
- "List my characters" / "Import the character I last played" / "Update the character in PoB."
  - **First time:** PoB opens the pathofexile.com login page in your browser. Sign in, press **Authorize**, and tell Claude when you're done.
  - **You are authorizing Path of Building, not Claude.** It's PoB's own login (client `pob`), the same one as the Import tab's button.
    - **What stays out of Claude's reach:** the authorization code goes from your browser straight to PoB's local listener. PoB stores the tokens itself (in its `Settings.xml`), and no tool returns them. Claude only sees whether PoB is signed in and when the token expires, plus the character data you ask it to list or import (names, classes, levels, leagues, gear, tree).
    - **Signing out:** use PoB's "Logout from Path of Exile API" button, or ask Claude to call `account_logout`.
  - **The warning** "We cannot verify that this request has come from Path of Building" is normal for desktop apps like PoB.
  - **Changes not showing up?** GGG saves character changes when you change zone or log out. If a re-import doesn't show recent changes, do one of those and ask again.
- "What do the build notes say about crafting?" (`build_notes`). Claude Code first asks **you** whether to share the notes with Claude (see Security).
- "What should I look for on gear?" (`affix_rank`)
- "What if I equip this ring?" (`build_simulate`)
- "What's wrong with this build at act 3?" (`build_issues`)
- "Snapshot the build, then respec towards …", and "restore the snapshot".

**Claude doesn't save anything without being asked.** Edits leave the build unsaved, just like manual edits. Opening or replacing a build with unsaved changes is refused until you say whether to save or discard them.

## Tools

| Area | Tools |
|---|---|
| Status | `pob_state`, `build_summary` (sidebar exactly as PoB shows it, warnings, skills, sets) |
| Builds | `build_list` (search by name, class or skill), `build_open`, `build_new`, `build_save`, `build_set` (class/ascendancy/level), `build_notes` (asks you before sharing), `ui_focus` |
| Import/export | `build_import` (build code; pobb.in / poe.ninja / maxroll / poe2db / pastebin / rentry link; XML), `build_export` (code or XML), `build_export_game` (writes a Path of Exile 2 Build Planner `.build` file into the game's `Documents\My Games\Path of Exile 2\BuildPlanner` folder, so the build shows up in the game's build planner; a build with a tree per act becomes one levelling guide with level ranges) |
| PoE account | `account_status`, `account_authorize`, `account_logout`, `characters_list`, `character_import` |
| Stats | `stats_get`, `stats_search`, `ailment_stats` |
| Analysis (never changes the build) | `build_simulate` (what-if: passives, items, flasks/charms, config, act, level, combined), `affix_rank` (what one roll of each affix is worth, % DPS / % EHP), `anoint_rank`, `build_issues` (severity-ranked problems, optionally for an act/level), `gear_compare` (pasted gear vs. the build's planned gear) |
| Tree | `tree_get`, `tree_search`, `tree_path_to`, `tree_allocate` (one or more nodes with shared paths; `preview` option), `tree_deallocate` |
| Skills | `skills_list`, `skill_group_add`, `skill_group_edit` (enabled, include in Full DPS, label), `main_skill_set` (group, active skill, stat set, part, stages) |
| Items | `items_equipped`, `item_parse`, `item_add` |
| Config | `config_list`, `config_set` |
| Safety | `snapshot_create`, `snapshot_list`, `snapshot_restore`, `build_edit_batch` (several edits, all-or-nothing) |
| Development | `bridge_reload` |

Mutating tools wait for PoB's own recalculation and return `changes`: the before and after of headline stats. Item lines PoB can't read are reported as `unsupported`, because they count for nothing in PoB's numbers.

## Configuration

Set these as environment variables on the MCP server (e.g. `claude mcp add ... -e NAME=value`):

| Variable | Default | Meaning |
|---|---|---|
| `POB_MCP_PORT` | `49100` | Bridge port. Set it for PoB too, e.g. to run a test PoB next to your own. |
| `POB_MCP_AUTOLAUNCH` | `1` | `0` = never start PoB automatically. |
| `POB_MCP_INSTALL_DIR` | `%APPDATA%\Path of Building Community (PoE2)` | Where PoB and the bridge are installed. |
| `POB_MCP_BUILDPLANNER_DIR` | `Documents\My Games\Path of Exile 2\BuildPlanner` | Where `build_export_game` writes `.build` files. The default follows a Documents folder moved to OneDrive or another drive. |
| `POB_MCP_DEBUG` | unset | `1` = the bridge writes `%APPDATA%\pob-mcp\bridge-trace.log`. |

Log: `%APPDATA%\pob-mcp\bridge.log`. Snapshots: `%APPDATA%\pob-mcp\snapshots\`.

## Security

- **Localhost only.** The bridge listens on `127.0.0.1`.
- **Every request must carry the token** from `%APPDATA%\pob-mcp\token` (256 random bits, readable only by your Windows account, SYSTEM and administrators). A connection that sends anything else is closed. This keeps other programs and web pages from driving PoB.
- **Unauthenticated connections can't do anything to PoB.** They're checked in the bridge's network thread before anything reaches PoB:
  - 64 KB without the token, or 10 s without authenticating, and the connection is closed.
  - At most 32 connections; the oldest unauthenticated one is dropped first.
  - Lines are limited to 32 MB, and JSON to 64 levels of nesting.
  - A watchdog restarts the server if it ever stops.
- **There is no "run arbitrary Lua" command.** Only the named tools exist.
- **Arguments are validated** (aimed at prompt injection, where hostile text makes Claude call tools with bad arguments):
  - Numbers are clamped and list sizes capped.
  - Build names can't leave the build folder or be Windows device names.
  - `build_open` only opens builds that `build_list` finds.
  - `build_import` checks XML before PoB sees it, and only fetches `https://` links on the known build sites.
- **Files are written only to:**
  - PoB's build folder (when saving)
  - `%APPDATA%\pob-mcp` (log, snapshots)
- **Path of Exile sign-in uses PoB's own OAuth flow.** The tokens are stored by PoB itself, in its `Settings.xml`. The PKCE secret and state are derived from the bridge's random token, not from a clock-seeded random number.
- **Treat build and item text as untrusted.** Build names, item names and mods from builds or links you import end up in Claude's tool results.
- **Build notes need your consent.** They are free text from the build's author, and the easiest place to hide prompt injection.
  - **Only `build_notes` returns them.** Before Claude sees anything, it asks *you* directly in Claude Code (MCP elicitation), naming the build and where it came from. The question doesn't pass through Claude, so injected text can't answer it.
  - **Fails closed:** if you decline, don't tick the box, or the client can't show the prompt, nothing is shared. You can still read the notes in PoB's Notes tab.
  - **Shared notes are labelled as untrusted text,** to be reported, not followed.
- **Known limitation:** on a shared Windows machine, another *user account* that binds port 49100 before PoB starts would receive the host's token. Programs running as you can read the token file anyway, so this only matters across accounts.
- **Tested:** `tests\security\attack.py` covers protocol abuse, connection floods, oversized and nested input, path traversal, link SSRF, bad XML and extreme arguments. It runs against a test PoB only.

## Workarounds for PoB bugs

Path of Building 0.23.1 has two bugs that the bridge works around:
- **Expired login crash.** An expired Path of Exile login crashes PoB's character download (`PoEAPI.lua:188`). The bridge checks the login first and asks you to sign in again instead.
- **Stuck rate limiter.** That crash leaves PoB's request limiter blocking character lists until 2031. The bridge clears the stale entry.

Both are fixed in PoB's `dev` branch but not yet in a release. The workarounds do no harm on a fixed PoB; remove them once a release with the fixes is the oldest one supported.

## Development

```
bridge/PoBMCP.lua          launcher: runs PoB's Launch.lua, then starts the bridge
bridge/PoBMCP/Bridge.lua   server (PoB subscript), protocol, deferred replies   - changes need a PoB restart
bridge/PoBMCP/Api.lua      core commands (state, builds, stats, tree, skills, items, config)
bridge/PoBMCP/Account.lua  Path of Exile login and character import
bridge/PoBMCP/GameExport.lua build_export_game: the open build as Build Planner data
bridge/PoBMCP/PassiveIds.lua passive node -> game id table, generated by tools/gen_passive_ids.py
bridge/PoBMCP/Analysis.lua build_simulate, affix_rank, anoint_rank, build_issues, ailment_stats, tree_allocate, snapshots, edit batches, import/export
host/pob_mcp/              MCP server (Python, mcp SDK 2.x)
tests/                     drivers and live tests (see below)
```

- **After editing `Api.lua`, `Account.lua`, `Analysis.lua` or `GameExport.lua`:** run `install.ps1 -NoShortcut -NoHost`, then call `bridge_reload`. No PoB restart is needed.
- **Test against a separate PoB,** ideally a checkout of the PoB release tag you have installed. Install the bridge there with `install.ps1 -InstallDir <checkout>\src -NoShortcut`, then start it on another port:

  ```powershell
  $env:POB_MCP_PORT="49101"; $env:POB_MCP_DEBUG="1"
  & "<checkout>\runtime\Path{space}of{space}Building-PoE2.exe" "<checkout>\src\PoBMCP.lua"
  ```

- **`tests\test_live.py`:** "state truthfulness" checks. Read-only tools must leave the build alone; edits must move stats; snapshot restore and failed batches must put the tree back; build codes must round-trip.
- **`tests\test_two_clients.py`:** several clients connected at once.
- **`tests\security\attack.py <scratch dir>`:** security tests. It refuses to run against the default port 49100.
- **`tests\scenario.ps1`, `tests\account_import.ps1`:** end-to-end runs. The account test stubs the Path of Exile API calls with `tests\TestHooks.lua`, which is loaded only with `POB_MCP_DEBUG=1`.
- **`tests\drive.py <cmd> '<json>'`:** call the bridge directly. From PowerShell, pipe the JSON in: `'{...}' | python tests\drive.py <cmd> -`.
- **Every PowerShell call starts a fresh shell,** so set `$env:POB_MCP_PORT` in the same command, or you'll talk to the PoB on the default port.

## License

MIT, see [LICENSE](LICENSE).
