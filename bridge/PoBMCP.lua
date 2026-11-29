#@ SimpleGraphic
-- pob-mcp launcher for Path of Building (PoE2).
--
-- Start PoB with this file instead of Launch.lua:
--   "Path of Building-PoE2.exe" "<install dir>\PoBMCP.lua"
-- It runs the stock Launch.lua unchanged, then starts the pob-mcp bridge (PoBMCP/Bridge.lua),
-- which lets the pob-mcp server read and edit the build open in this window.
-- Neither this file nor PoBMCP/ is in PoB's update manifest, so auto-updates leave them alone.

local scriptDir = GetScriptPath()
dofile(scriptDir .. "/Launch.lua")

local ok, err = pcall(function()
	local bridge = dofile(scriptDir .. "/PoBMCP/Bridge.lua")
	bridge.Install(scriptDir)
end)
if not ok then
	ConPrintf("pob-mcp: bridge failed to start: %s", tostring(err))
end
