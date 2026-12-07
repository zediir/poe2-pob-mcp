-- pob-mcp: build_export_game. Turns the open build into Path of Exile 2 Build Planner data (the game's own *.build
-- JSON, https://www.pathofexile.com/developer/docs/game#buildplanner). The host writes the files into the game's
-- BuildPlanner folder; this side only reads the build.
--
-- Schema (Version 1, experimental): Build { name, ?author, ?description, ?ascendancy, ?passives, ?skills,
-- ?inventory_slots }. Passives are PassiveSkills ids ("lightning14"), gems are BaseItemTypes ids
-- ("Metadata/Items/Gems/SkillGemEarthquake"), slots are Inventories ids ("Helm1"). Entries may be a bare id
-- string or an object with ?additional_text (shown on hover; supports <b>{..}, <rgb(r,g,b)>{..} markup).

return function(api, h)

local Fail, bridge, currentBuild = h.Fail, h.bridge, h.currentBuild
local t_insert, t_sort, s_format = table.insert, table.sort, string.format

-- PoB item slot -> the game's inventory id (PoB dev Data/InventorySlots.lua, game data)
local INVENTORY_SLOTS = {
	{ "Weapon 1", "Weapon1", 0 }, { "Weapon 2", "Offhand1", 0 },
	{ "Weapon 1 Swap", "Weapon2", 0 }, { "Weapon 2 Swap", "Offhand2", 0 },
	{ "Helmet", "Helm1", 0 }, { "Body Armour", "BodyArmour1", 0 }, { "Gloves", "Gloves1", 0 },
	{ "Boots", "Boots1", 0 }, { "Amulet", "Amulet1", 0 }, { "Ring 1", "Ring1", 0 }, { "Ring 2", "Ring2", 0 },
	{ "Ring 3", "Ring3", 0 }, { "Belt", "Belt1", 0 },
	{ "Flask 1", "Flask1", 0 }, { "Flask 2", "Flask1", 1 },
	{ "Charm 1", "Flask1", 2 }, { "Charm 2", "Flask1", 3 }, { "Charm 3", "Flask1", 4 },
}

-- Released PoB tree data has no PassiveSkills ids; a newer PoB sets node.stringId itself. Otherwise use the
-- table generated from PoB dev (tools/gen_passive_ids.py), loaded on first use.
local passiveIdTable
local function passiveIdsFor(treeVersion)
	if passiveIdTable == nil then
		local chunk = loadfile(bridge.scriptDir .. "/PoBMCP/PassiveIds.lua")
		passiveIdTable = chunk and chunk() or false
	end
	return passiveIdTable and passiveIdTable[treeVersion]
end

-- The markup uses { } as delimiters, so braces in the text itself would break it. PoB colour codes go too.
local function plainText(s)
	s = tostring(s or "")
	s = s:gsub("%^x%x%x%x%x%x%x", ""):gsub("%^%d", "")
	return (s:gsub("[{}]", ""))
end

local function markupColour(code)
	local hex = code and code:match("%^x(%x%x%x%x%x%x)")
	if not hex then return nil end
	return s_format("<rgb(%d, %d, %d)>", tonumber(hex:sub(1, 2), 16), tonumber(hex:sub(3, 4), 16), tonumber(hex:sub(5, 6), 16))
end

local function coloured(code, text)
	local tag = markupColour(code)
	return tag and (tag .. "{" .. text .. "}") or text
end

local function ascendancyOf(spec)
	local class = spec.tree.classes[spec.curClassId]
	local asc = class and class.classes and spec.curAscendClassId and class.classes[spec.curAscendClassId]
	return asc and asc.internalId ~= "" and asc.internalId or nil
end

---------------------------------------------------------------------------
-- Passives
---------------------------------------------------------------------------

local function exportPassives(spec, notes, stats)
	local idMap = passiveIdsFor(spec.treeVersion)
	local nodeIds = {}
	for nodeId, node in pairs(spec.allocNodes) do
		if type(nodeId) == "number" and nodeId < 65536 -- cluster subgraph nodes aren't in PassiveSkills
			and node.type ~= "ClassStart" and node.type ~= "AscendClassStart"
			and not (node.isGrantedPassive and node.isFreeAllocate) then
			t_insert(nodeIds, nodeId)
		end
	end
	t_sort(nodeIds)
	local out, missing = {}, 0
	for _, nodeId in ipairs(nodeIds) do
		local node = spec.allocNodes[nodeId]
		local id = node.stringId or (idMap and idMap[nodeId])
		if not id then
			missing = missing + 1
		else
			local text = {}
			-- The format has no field for the attribute choice of a +attribute node, so say it on hover
			local override = spec.hashOverrides and spec.hashOverrides[nodeId]
			if override and override.isAttribute and override.dn then
				t_insert(text, "Choose <b>{" .. plainText(override.dn) .. "}")
			end
			local note = notes and spec.nodeNotes and spec.nodeNotes[nodeId]
			if note and note ~= "" then t_insert(text, plainText(note)) end
			local weaponSet = (spec.nodes[nodeId] or node).allocMode
			if #text == 0 and (not weaponSet or weaponSet == 0) then
				t_insert(out, id)
			else
				t_insert(out, {
					id = id,
					weapon_set = (weaponSet and weaponSet ~= 0) and weaponSet or nil,
					additional_text = #text > 0 and table.concat(text, "\n") or nil,
				})
			end
		end
	end
	if missing > 0 then
		if not idMap then
			Fail("UNSUPPORTED_TREE", s_format("the tree '%s' uses tree version %s, which has no Path of Exile 2 passive ids; "
				.. "convert it to the current tree version in PoB first", spec.title or "Default", tostring(spec.treeVersion)))
		end
		t_insert(stats.warnings, s_format("%d allocated passive(s) have no game id and were left out", missing))
	end
	stats.passives = #out
	return out
end

---------------------------------------------------------------------------
-- Skills
---------------------------------------------------------------------------

-- The schema has no gem level; PoB's level/quality goes on hover, as PoB's own exporter does. Plain level 1
-- supports get no text. An author note on the gem replaces it, if notes are wanted.
local function gemText(gem, isSupport, notes)
	if notes and gem.note and gem.note ~= "" then return plainText(gem.note) end
	local level, quality = tonumber(gem.level), tonumber(gem.quality) or 0
	if not level or level <= 0 or (isSupport and level == 1 and quality == 0) then return nil end
	if quality > 0 then return s_format("Level %d, %d%% Quality", level, quality) end
	return s_format("Level %d", level)
end

local function isSupportGem(gem)
	return gem.gemData and gem.gemData.grantedEffect and gem.gemData.grantedEffect.support
end

-- The group's main active gem. Only the active skill set has displaySkillList, so other sets count the gems.
local function mainActiveGem(group)
	local index = tonumber(group.mainActiveSkill) or 1
	if group.displaySkillList then
		local skill = group.displaySkillList[index]
		return skill and skill.activeEffect and skill.activeEffect.srcInstance
	end
	local actives = {}
	for _, gem in ipairs(group.gemList) do
		if gem.enabled ~= false and gem.gemData and not isSupportGem(gem) then t_insert(actives, gem) end
	end
	return actives[index] or actives[1]
end

local function exportSkills(skillSet, notes, stats)
	local out, skipped = {}, {}
	for _, group in ipairs(skillSet and skillSet.socketGroupList or {}) do
		-- Groups granted by items or the tree (source set) aren't gems the player cuts
		if group.enabled ~= false and not group.source and group.gemList and #group.gemList > 0 then
			local active = mainActiveGem(group)
			local gemData = active and active.gemData
			if gemData and gemData.tags and gemData.tags.meta then
				-- "Meta gems are currently not supported" in the Build Planner
				t_insert(skipped, gemData.name or gemData.gameId)
			elseif gemData and gemData.gameId then
				local entry = { id = gemData.gameId, additional_text = gemText(active, false, notes) }
				local supports = {}
				for _, gem in ipairs(group.gemList) do
					if gem ~= active and gem.enabled ~= false and isSupportGem(gem) and gem.gemData.gameId then
						local text = gemText(gem, true, notes)
						t_insert(supports, text and { id = gem.gemData.gameId, additional_text = text } or gem.gemData.gameId)
					end
				end
				if #supports > 0 then entry.support_skills = supports end
				if not entry.additional_text and not entry.support_skills then entry = entry.id end
				t_insert(out, entry)
				-- Other active gems in the group are cut separately in PoE2: list them on their own
				for _, gem in ipairs(group.gemList) do
					local data = gem.gemData
					if gem ~= active and gem.enabled ~= false and data and data.gameId and not isSupportGem(gem) then
						if data.tags and data.tags.meta then
							t_insert(skipped, data.name or data.gameId)
						else
							local text = gemText(gem, false, notes)
							t_insert(out, text and { id = data.gameId, additional_text = text } or data.gameId)
						end
					end
				end
			end
		end
	end
	if #skipped > 0 then
		t_insert(stats.warnings, "meta gems are not supported by the Build Planner and were left out: " .. table.concat(skipped, ", "))
	end
	stats.skills = #out
	return out
end

---------------------------------------------------------------------------
-- Gear
---------------------------------------------------------------------------

-- Item name in its rarity colour, then the mod lines in PoB's mod colours
local function itemText(item)
	local parts = {}
	local name = plainText(item.name or "?"):gsub(", ", "\n")
	t_insert(parts, coloured(colorCodes[item.rarity], "<b>{" .. name .. "}"))
	for _, list in ipairs({ item.enchantModLines, item.runeModLines, item.implicitModLines, item.explicitModLines }) do
		for _, modLine in ipairs(list or {}) do
			local count = (modLine.line and modLine.line ~= "") and item:GetModLineVariantCount(modLine) or 0
			local formatted = count > 0 and itemLib.formatModLine(modLine)
			if formatted then
				local line = coloured(formatted:match("^%^x%x%x%x%x%x%x"), plainText(formatted))
				for _ = 1, count do t_insert(parts, line) end
			end
		end
	end
	return table.concat(parts, "\n")
end

-- The slot's author note if there is one (and notes are wanted), else the equipped item
local function exportGear(itemsTab, itemSet, notes, stats)
	local out = {}
	for _, slot in ipairs(INVENTORY_SLOTS) do
		local entry = itemSet and itemSet[slot[1]]
		local item = entry and entry.selItemId and entry.selItemId ~= 0 and itemsTab.items[entry.selItemId]
		local note = notes and entry and entry.note and entry.note ~= "" and plainText(entry.note)
		if note or item then
			t_insert(out, { inventory_id = slot[2], slot_x = slot[3], additional_text = note or itemText(item) })
		end
	end
	stats.gearSlots = #out
	return out
end

---------------------------------------------------------------------------
-- Loadouts and the command
---------------------------------------------------------------------------

local function activeSelection(build)
	local skillsTab, itemsTab = build.skillsTab, build.itemsTab
	return {
		spec = build.spec,
		skillSet = skillsTab.skillSets[skillsTab.activeSkillSetId],
		itemSet = itemsTab.activeItemSet,
	}
end

-- PoB's loadouts: tree/skill/item/config sets matched by title or a {tag}
local function loadouts(build)
	build:SyncLoadouts()
	local res = {}
	for _, displayName in ipairs(build.controls.buildLoadouts.list or {}) do
		if displayName ~= "No Loadouts" and not displayName:find("^%^7%^7") then
			local ids = build:GetLoadoutByName(displayName)
			if ids and ids.specId then
				t_insert(res, {
					name = (displayName:gsub(" {.-}$", "")),
					spec = build.treeTab.specList[ids.specId],
					skillSet = ids.skillSetId and build.skillsTab.skillSets[ids.skillSetId],
					itemSet = ids.itemSetId and build.itemsTab.itemSets[ids.itemSetId],
				})
			end
		end
	end
	return res
end

local function exportOne(build, sel, meta)
	local stats = { warnings = {} }
	local spec = sel.spec
	local data = {
		name = meta.name,
		author = meta.author,
		description = meta.description,
	}
	-- Leaving a part out leaves its field out, so the game shows no hints for it
	if meta.parts.passives then
		data.ascendancy = ascendancyOf(spec)
		data.passives = exportPassives(spec, meta.notes, stats)
	end
	if meta.parts.skills then data.skills = exportSkills(sel.skillSet, meta.notes, stats) end
	if meta.parts.gear then data.inventory_slots = exportGear(build.itemsTab, sel.itemSet, meta.notes, stats) end
	return data, stats
end

function api.build_export_game(args)
	local build = currentBuild()
	local baseName = h.strip(args.name)
	if not baseName or baseName == "" then baseName = build.buildName or "Unnamed" end
	local meta = {
		author = args.author and h.strip(args.author) or nil,
		description = args.description and tostring(args.description) or nil,
		notes = args.notes ~= false,
		parts = {},
	}
	local PARTS = { passives = true, skills = true, gear = true }
	if args.parts == nil then
		meta.parts = { passives = true, skills = true, gear = true }
	else
		if type(args.parts) ~= "table" then Fail("BAD_ARGS", "parts must be a list of: passives, skills, gear") end
		for _, part in ipairs(args.parts) do
			if not PARTS[part] then Fail("BAD_ARGS", s_format("unknown part '%s'; parts are: passives, skills, gear", tostring(part))) end
			meta.parts[part] = true
		end
		if not next(meta.parts) then Fail("BAD_ARGS", "parts is empty; pick at least one of: passives, skills, gear") end
	end
	local selections = {}
	if args.loadout == nil or args.loadout == "" then
		t_insert(selections, { name = nil, sel = activeSelection(build) })
	else
		local all = loadouts(build)
		if args.loadout == "*" then
			for _, l in ipairs(all) do t_insert(selections, { name = l.name, sel = l }) end
			if #selections == 0 then t_insert(selections, { name = nil, sel = activeSelection(build) }) end
		else
			for _, l in ipairs(all) do
				if l.name:lower() == tostring(args.loadout):lower() then t_insert(selections, { name = l.name, sel = l }) end
			end
			if #selections == 0 then
				local names = {}
				for _, l in ipairs(all) do t_insert(names, l.name) end
				Fail("NOT_FOUND", s_format("no loadout named '%s'; loadouts: %s", tostring(args.loadout),
					#names > 0 and table.concat(names, ", ") or "(none)"))
			end
		end
	end
	local files = {}
	for _, entry in ipairs(selections) do
		meta.name = entry.name and (baseName .. " - " .. entry.name) or baseName
		local data, stats = exportOne(build, entry.sel, meta)
		t_insert(files, {
			loadout = entry.name,
			tree = entry.sel.spec.title or "Default",
			build = data,
			summary = {
				ascendancy = data.ascendancy, passives = stats.passives, skills = stats.skills,
				gearSlots = stats.gearSlots,
			},
			warnings = stats.warnings,
		})
	end
	return { buildName = build.buildName, files = files }
end

end
