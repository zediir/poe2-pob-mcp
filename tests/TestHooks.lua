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

end
