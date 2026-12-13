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

-- Released PoB tree data has no PassiveSkills ids, so use the table generated from PoB dev
-- (tools/gen_passive_ids.py), loaded on first use. A tree version with no table of its own falls back to the
-- newest older one: passives keep their node number and PassiveSkills id across versions, and passives new in
-- that version are reported as missing.
local passiveIdTable
local function versionKey(v)
	local major, minor = tostring(v or ""):match("^(%d+)_(%d+)$")
	return major and (tonumber(major) * 1000 + tonumber(minor)) or nil
end
local function passiveIdsFor(treeVersion)
	if passiveIdTable == nil then
		local chunk = loadfile(bridge.scriptDir .. "/PoBMCP/PassiveIds.lua")
		passiveIdTable = chunk and chunk() or false
	end
	if not passiveIdTable then return nil end
	if passiveIdTable[treeVersion] then return passiveIdTable[treeVersion], treeVersion end
	local want, best, bestKey = versionKey(treeVersion), nil, nil
	if not want then return nil end
	for version in pairs(passiveIdTable) do
		local key = versionKey(version)
		if key and key < want and (not bestKey or key > bestKey) then best, bestKey = version, key end
	end
	return best and passiveIdTable[best], best
end

-- PoB's 1.0 tree data sets node.stringId to the passive's display name ("Attack Damage"), not its PassiveSkills
-- id ("attack_speed25"). Only use it when it can be an id: no spaces, and not just the node's name.
local function stringIdOf(node)
	local id = node.stringId
	if type(id) ~= "string" or not id:match("^[%w_]+$") or id == node.dn or id == node.name then return nil end
	return id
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
	local idMap, idMapVersion = passiveIdsFor(spec.treeVersion)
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
		local id = stringIdOf(node) or (idMap and idMap[nodeId])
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
	if idMap and idMapVersion ~= spec.treeVersion and #out > 0 then
		t_insert(stats.warnings, s_format("tree version %s has no passive id table; ids were taken from version %s",
			tostring(spec.treeVersion), tostring(idMapVersion)))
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

-- Loadouts like PoB's: each tree with the skill set and item set of the same title (or the same {tag}); a build
-- with only one skill or item set uses it for every tree. Done here rather than with PoB's SyncLoadouts, which
-- prefixes trees on an older tree version with "[0.4] " and then matches none of their sets.
local function loadouts(build)
	local function key(title)
		title = tostring(title or "Default")
		local tag = title:match("{(%w+)}%s*$")
		if tag then return "{" .. tag .. "}" end
		return title:gsub("^%s+", ""):gsub("%s+$", ""):lower()
	end
	local function setsByKey(orderList, sets)
		local byKey = {}
		for _, id in ipairs(orderList) do
			local k = key(sets[id].title)
			byKey[k] = byKey[k] or sets[id]
		end
		return byKey, #orderList == 1 and sets[orderList[1]] or nil
	end
	local skillsTab, itemsTab = build.skillsTab, build.itemsTab
	local skillByKey, onlySkillSet = setsByKey(skillsTab.skillSetOrderList, skillsTab.skillSets)
	local itemByKey, onlyItemSet = setsByKey(itemsTab.itemSetOrderList, itemsTab.itemSets)
	local res = {}
	for _, spec in ipairs(build.treeTab.specList) do
		local k = key(spec.title)
		local skillSet, itemSet = onlySkillSet or skillByKey[k], onlyItemSet or itemByKey[k]
		if skillSet and itemSet then
			t_insert(res, {
				name = (tostring(spec.title or "Default"):gsub("%s*{%w+}%s*$", "")),
				spec = spec, skillSet = skillSet, itemSet = itemSet,
			})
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

---------------------------------------------------------------------------
-- Combining loadouts into one levelling guide
---------------------------------------------------------------------------

-- First area level of each campaign act (PoB Data/WorldAreas.lua, 0.4/0.5; act 6 there is the interludes)
local ACT_START = { [1] = 1, [2] = 16, [3] = 33, [4] = 46 }
local INTERLUDES_START, ENDGAME_START = 54, 65

-- The character level a loadout starts at, from its title: "Lvl 7-15", "Level 20+", "A3 Respec", "Act 2",
-- "Interludes", "Endgame"/"Maps". nil if the title doesn't say.
local function stageStartFromTitle(title)
	local t = tostring(title or ""):lower()
	local level = t:match("^%s*(%d+)%s*%-") or t:match("lvl%.?%s*(%d+)") or t:match("level%s*(%d+)") or t:match("lv%.?%s*(%d+)")
	if level then return tonumber(level) end
	local act = t:match("^%s*a(%d+)%f[%D]") or t:match("act%s*(%d+)")
	if act then return ACT_START[tonumber(act)] end
	if t:find("interlude", 1, true) then return INTERLUDES_START end
	if t:find("endgame", 1, true) or t:find("end game", 1, true) or t:find("map", 1, true) or t:find("atlas", 1, true) then
		return ENDGAME_START
	end
	return nil
end

-- Group per-stage entries into runs of consecutive stages with the same key.
-- items(stage) returns { {key=, value=}, ... }; a run is { key, values = {...}, from, to } in first-seen order.
local function runsOf(stages, first, last, items)
	local open, out = {}, {}
	for i = first, last do
		local stage, seen = stages[i], {}
		for _, kv in ipairs(items(stage)) do
			if not seen[kv.key] then
				seen[kv.key] = true
				local run = open[kv.key]
				if run and run.last == i - 1 then
					run.last, run.to = i, stage.to
					t_insert(run.values, kv.value)
				else
					run = { key = kv.key, first = i, last = i, from = stage.from, to = stage.to, values = { kv.value } }
					open[kv.key] = run
					t_insert(out, run)
				end
			end
		end
	end
	return out
end

local function entryId(e) return type(e) == "table" and e.id or e end
local function entryText(e) return type(e) == "table" and e.additional_text or nil end

-- The same text in every stage of a run, else none (e.g. a gem's "Level N" hint that changes on the way)
local function commonText(values)
	local text = entryText(values[1])
	for i = 2, #values do
		if entryText(values[i]) ~= text then return nil end
	end
	return text
end

local function combineStages(stages, meta)
	local whole = { stages[1].from, 100 }
	local function interval(run)
		if run.from <= whole[1] and run.to >= whole[2] then return nil end
		return { run.from, run.to }
	end
	local function withInterval(id, run, extra)
		local entry = extra or {}
		entry.id = id
		entry.level_interval = interval(run)
		local fields = 0
		for _ in pairs(entry) do fields = fields + 1 end
		return fields == 1 and id or entry -- nothing but the id: the bare-string form
	end
	local data = { name = meta.name, author = meta.author, description = meta.description }
	local counts = {}

	if meta.parts.passives then
		for _, stage in ipairs(stages) do data.ascendancy = stage.data.ascendancy or data.ascendancy end
		local runs = runsOf(stages, 1, #stages, function(stage)
			local res = {}
			for _, e in ipairs(stage.data.passives or {}) do
				local ws = type(e) == "table" and e.weapon_set or 0
				t_insert(res, { key = entryId(e) .. "\0" .. ws .. "\0" .. (entryText(e) or ""), value = e })
			end
			return res
		end)
		data.passives = {}
		for _, run in ipairs(runs) do
			local e = run.values[1]
			t_insert(data.passives, withInterval(entryId(e), run,
				{ weapon_set = type(e) == "table" and e.weapon_set or nil, additional_text = entryText(e) }))
		end
		counts.passives = #data.passives
	end

	if meta.parts.skills then
		-- Per stage: skill id -> its supports (merged if the skill is in several groups)
		for _, stage in ipairs(stages) do
			stage.skillMap, stage.skillOrder = {}, {}
			for _, e in ipairs(stage.data.skills or {}) do
				local id = entryId(e)
				if not stage.skillMap[id] then
					stage.skillMap[id] = { entry = e, supports = {} }
					t_insert(stage.skillOrder, id)
				end
				for _, s in ipairs(type(e) == "table" and e.support_skills or {}) do
					t_insert(stage.skillMap[id].supports, s)
				end
			end
		end
		local runs = runsOf(stages, 1, #stages, function(stage)
			local res = {}
			for _, id in ipairs(stage.skillOrder) do t_insert(res, { key = id, value = stage.skillMap[id].entry }) end
			return res
		end)
		data.skills = {}
		for _, run in ipairs(runs) do
			local supportRuns = runsOf(stages, run.first, run.last, function(stage)
				local res = {}
				for _, s in ipairs(stage.skillMap[run.key].supports) do t_insert(res, { key = entryId(s), value = s }) end
				return res
			end)
			local supports = {}
			for _, srun in ipairs(supportRuns) do
				t_insert(supports, withInterval(srun.key, srun, { additional_text = commonText(srun.values) }))
			end
			t_insert(data.skills, withInterval(run.key, run, {
				additional_text = commonText(run.values),
				support_skills = #supports > 0 and supports or nil,
			}))
		end
		counts.skills = #data.skills
	end

	if meta.parts.gear then
		local slotOrder = {}
		for i, slot in ipairs(INVENTORY_SLOTS) do slotOrder[slot[2] .. "/" .. slot[3]] = slotOrder[slot[2] .. "/" .. slot[3]] or i end
		local runs = runsOf(stages, 1, #stages, function(stage)
			local res = {}
			for _, e in ipairs(stage.data.inventory_slots or {}) do
				t_insert(res, { key = e.inventory_id .. "/" .. e.slot_x .. "\0" .. (e.additional_text or ""), value = e })
			end
			return res
		end)
		t_sort(runs, function(a, b)
			local sa, sb = slotOrder[a.values[1].inventory_id .. "/" .. a.values[1].slot_x], slotOrder[b.values[1].inventory_id .. "/" .. b.values[1].slot_x]
			if sa ~= sb then return sa < sb end
			return a.from < b.from
		end)
		data.inventory_slots = {}
		for _, run in ipairs(runs) do
			local e = run.values[1]
			t_insert(data.inventory_slots, { inventory_id = e.inventory_id, slot_x = e.slot_x,
				level_interval = interval(run), additional_text = e.additional_text })
		end
		counts.gearSlots = #data.inventory_slots
	end
	return data, counts
end

-- Order the loadouts as levelling stages: from the stages argument ({ {loadout=, level=}, ... }) or the titles.
-- Each stage lasts until the next one starts.
local function levellingStages(all, given)
	local stages = {}
	if given then
		if type(given) ~= "table" or #given == 0 then Fail("BAD_ARGS", "stages must be a list of {loadout, level}") end
		for _, s in ipairs(given) do
			local found
			for _, l in ipairs(all) do
				if l.name:lower() == tostring(s.loadout or ""):lower() then found = l end
			end
			if not found then Fail("NOT_FOUND", s_format("stages: no loadout named '%s'", tostring(s.loadout))) end
			local level = tonumber(s.level)
			if not level or level < 1 or level > 100 then Fail("BAD_ARGS", s_format("stages: '%s' needs a level from 1 to 100", found.name)) end
			t_insert(stages, { name = found.name, sel = found, from = math.floor(level) })
		end
	else
		local unknown = {}
		for _, l in ipairs(all) do
			local from = stageStartFromTitle(l.name)
			if from then t_insert(stages, { name = l.name, sel = l, from = from }) else t_insert(unknown, l.name) end
		end
		if #unknown > 0 then
			Fail("LEVELS_NEEDED", s_format("can't tell the starting level of loadout(s) %s from their titles; pass stages "
				.. "= [{loadout, level}, ...] with the character level each loadout starts at (or separate=true for one "
				.. "file per loadout)", "'" .. table.concat(unknown, "', '") .. "'"))
		end
	end
	t_sort(stages, function(a, b) return a.from < b.from end)
	for i = 2, #stages do
		if stages[i].from == stages[i - 1].from then
			Fail("LEVELS_NEEDED", s_format("loadouts '%s' and '%s' both start at level %d; pass stages to set their levels",
				stages[i - 1].name, stages[i].name, stages[i].from))
		end
	end
	for i, stage in ipairs(stages) do
		stage.to = stages[i + 1] and (stages[i + 1].from - 1) or 100
	end
	return stages
end

-- Why loadouts can't share one file, or nil
local function notCombinable(stages)
	local classId, ascendancy
	for _, stage in ipairs(stages) do
		local spec = stage.sel.spec
		if classId and spec.curClassId ~= classId then return "the loadouts use different classes" end
		classId = spec.curClassId
		local asc = ascendancyOf(spec)
		if asc and ascendancy and asc ~= ascendancy then return "the loadouts use different ascendancies" end
		ascendancy = asc or ascendancy
	end
	return nil
end

---------------------------------------------------------------------------
-- The command
---------------------------------------------------------------------------

local function fileEntry(name, sel, data, stats)
	return {
		loadout = name,
		tree = sel.spec.title or "Default",
		build = data,
		summary = { ascendancy = data.ascendancy, passives = stats.passives, skills = stats.skills, gearSlots = stats.gearSlots },
		warnings = stats.warnings,
	}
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

	local files = {}
	local function exportSeparately(list)
		for _, l in ipairs(list) do
			meta.name = l.name and (baseName .. " - " .. l.name) or baseName
			local data, stats = exportOne(build, l.sel, meta)
			t_insert(files, fileEntry(l.name, l.sel, data, stats))
		end
	end

	local all = (args.loadout and args.loadout ~= "" or args.stages) and loadouts(build) or {}
	if args.stages or args.loadout == "*" then
		if #all <= 1 or (args.separate and not args.stages) then
			local list = {}
			for _, l in ipairs(all) do t_insert(list, { name = l.name, sel = l }) end
			if #list == 0 then list = { { name = nil, sel = activeSelection(build) } } end
			if #list == 1 then list[1].name = nil end
			exportSeparately(list)
			return { buildName = build.buildName, files = files }
		end
		local stages = levellingStages(all, args.stages)
		local why = notCombinable(stages)
		if why then
			exportSeparately(stages)
			for _, f in ipairs(files) do t_insert(f.warnings, "not combined into one file: " .. why) end
			return { buildName = build.buildName, files = files }
		end
		-- Export each stage on its own, then merge them with level intervals
		local warnings = {}
		for _, stage in ipairs(stages) do
			meta.name = baseName
			local data, stats = exportOne(build, stage.sel, meta)
			stage.data = data
			for _, w in ipairs(stats.warnings) do t_insert(warnings, stage.name .. ": " .. w) end
		end
		meta.name = baseName
		local data, counts = combineStages(stages, meta)
		local stageList = {}
		for _, stage in ipairs(stages) do t_insert(stageList, { loadout = stage.name, levels = { stage.from, stage.to } }) end
		local entry = fileEntry(nil, stages[1].sel, data, counts)
		entry.tree = nil
		entry.stages = stageList
		entry.warnings = warnings
		t_insert(files, entry)
		return { buildName = build.buildName, files = files }
	end

	if args.loadout == nil or args.loadout == "" then
		exportSeparately({ { name = nil, sel = activeSelection(build) } })
	else
		local found
		for _, l in ipairs(all) do
			if l.name:lower() == tostring(args.loadout):lower() then found = l end
		end
		if not found then
			local names = {}
			for _, l in ipairs(all) do t_insert(names, l.name) end
			Fail("NOT_FOUND", s_format("no loadout named '%s'; loadouts: %s", tostring(args.loadout),
				#names > 0 and table.concat(names, ", ") or "(none)"))
		end
		exportSeparately({ { name = found.name, sel = found } })
	end
	return { buildName = build.buildName, files = files }
end

end
