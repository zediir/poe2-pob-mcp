-- Test-only bridge commands. Copied into a TEST PoB's PoBMCP\ folder by tests\account_import.ps1;
-- install.ps1 never ships it, and Api.lua only loads it when POB_MCP_DEBUG=1.
--
-- test_stub_poe: replace the PoE API network calls with canned responses and pretend to be signed in,
-- so the character list/import path (bridge state machine + PoB's own ImportTab code) runs offline.

return function(api, h)

local dkjson = require("dkjson")

local function character()
	return {
		name = "StubTotems",
		class = "Warrior",
		league = "Standard",
		level = 38,
		passives = { hashes = {}, specialisations = {}, skill_overrides = {}, jewel_data = {}, quest_stats = {} },
		jewels = {},
		equipment = {
			{ id = "stub-weapon", frameType = 2, name = "Brood Thumper", typeLine = "Wooden Club", inventoryId = "Weapon",
				ilvl = 30, properties = {}, explicitMods = { "42% increased Physical Damage", "+18 to maximum Life" } },
			{ id = "stub-body", frameType = 2, name = "Grim Pelt", typeLine = "Rusted Cuirass", inventoryId = "BodyArmour",
				ilvl = 30, properties = {}, explicitMods = { "+38 to maximum Life", "+15% to Cold Resistance" } },
		},
		skills = {
			{ support = false, typeLine = "Shockwave Totem",
				properties = { { name = "Level", values = { { "10", 0 } } }, { name = "Quality", values = { { "+0%", 0 } } } },
				socketedItems = {} },
		},
	}
end

function api.test_stub_poe(args)
	local a = launch.main.api or new("PoEAPI")
	launch.main.api = a
	a.authToken, a.refreshToken, a.tokenExpiry = "stub", "stub", os.time() + 3600
	a.DownloadCharacterList = function(self, realm, callback)
		local list = { characters = { { name = "StubTotems", class = "Warrior", league = "Standard", level = 38 },
			{ name = "StubWitch", class = "Witch", league = "Standard", level = 12 } } }
		callback(dkjson.encode(list))
	end
	a.DownloadCharacter = function(self, realm, name, callback)
		if name ~= "StubTotems" then callback(nil, "Response code: 404") return end
		callback(dkjson.encode({ character = character() }))
	end
	return { stubbed = true }
end

-- test_exit: on the next frame (after this reply is sent) call Exit(), Restart(), or mode "update": PoB's own
-- launch:ApplyUpdate("basic") (spawns Update.exe, then Exit()); only safe with no pending update files.
-- Mode "apply" presses the update popup's Update button: CanExit, then ApplyUpdate(launch.updateAvailable).
if not launch.pobmcpTestExitHooked then
	launch.pobmcpTestExitHooked = true
	local origOnFrame = launch.OnFrame
	function launch:OnFrame()
		origOnFrame(self)
		local mode = launch.pobmcpTestExit
		if mode then
			launch.pobmcpTestExit = nil
			if mode == "restart" then
				Restart()
			elseif mode == "update" then
				launch:ApplyUpdate("basic")
			elseif mode == "apply" then
				local ret = launch.main:CallMode("CanExit", "UPDATE")
				if ret == nil or ret == true then launch:ApplyUpdate(launch.updateAvailable) end
			else
				Exit()
			end
		end
	end
end

local EXIT_MODES = { restart = true, update = true, apply = true }
function api.test_exit(args)
	if args.mode == "apply" and not (launch.updateAvailable and launch.updateAvailable ~= "none") then
		h.Fail("BAD_ARGS", "no update is ready (launch.updateAvailable = " .. tostring(launch.updateAvailable) .. ")")
	end
	launch.pobmcpTestExit = EXIT_MODES[args.mode] and args.mode or "exit"
	return { scheduled = launch.pobmcpTestExit }
end

-- test_beta: what ticking "Opt-in to weekly beta test builds" and saving Options does, then "Check for Update".
-- PoB ignores a check while another runs (e.g. its own check at startup): that fails with BUSY, so wait and retry.
function api.test_beta(args)
	if launch.updateCheckRunning then
		h.Fail("BUSY", "an update check is already running (PoB checks at startup); try again when it is done")
	end
	local main = launch.main
	main.betaTest = args.enable ~= false
	main:SetManifestBranch(main.betaTest and "beta" or "master")
	main:SaveSettings()
	launch.updateAvailable = nil
	launch:CheckForUpdate()
	return { betaTest = main.betaTest, devMode = launch.devMode, checkStarted = launch.updateCheckRunning == true }
end

-- test_update_status: the update check's state (updateAvailable: nil while checking, "none", "normal" or "basic")
function api.test_update_status()
	return {
		version = launch.versionNumber, branch = launch.versionBranch, devMode = launch.devMode,
		checking = launch.updateCheckRunning == true, updateAvailable = launch.updateAvailable,
		progress = launch.updateProgress, error = launch.updateErrMsg,
	}
end

end
