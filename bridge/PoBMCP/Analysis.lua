-- pob-mcp: analysis commands that read the open build without changing it (build_simulate, affix_rank, anoint_rank,
-- build_issues, ailment_stats) plus multi-node tree allocation, snapshots, edit batches and build import/export.

return function(api, h)

local Defer, Fail, log, bridge = h.Defer, h.Fail, h.log, h.bridge
local strip, isFinite, currentBuild, outputOf = h.strip, h.isFinite, h.currentBuild, h.outputOf
local headline, headlineOf, diff, recalcNow = h.headline, h.headlineOf, h.diff, h.recalcNow
local construct = h.construct
local t_insert, t_sort, s_format = table.insert, table.sort, string.format

-- Long rankings run in slices of this many ms per frame. Each slice ends with one PoB frame (~15 ms), so a
-- bigger slice wastes less time on frames; 100 ms keeps the window usable (about 9 frames a second).
local FRAME_BUDGET_MS = 100

---------------------------------------------------------------------------
-- Shared helpers
---------------------------------------------------------------------------

local function round(v, digits)
	local m = 10 ^ (digits or 2)
	return math.floor(v * m + 0.5) / m
end

local function pctChange(before, after)
	if not isFinite(before) or not isFinite(after) or before == 0 then return nil end
	return round((after - before) / math.abs(before) * 100, 2)
end

-- Like diff(), plus % change for numbers
local function diffPct(before, after)
	local d = diff(before, after)
	for _, entry in pairs(d) do
		entry.pct = pctChange(entry.before, entry.after)
	end
	return d
end

-- Damage figure used for comparisons: Full DPS if the build uses it, else combined player + minion DPS
local function dpsOf(out)
	if isFinite(out.FullDPS) and out.FullDPS > 0 then return out.FullDPS, "FullDPS" end
	return (out.CombinedDPS or 0) + (out.Minion and out.Minion.CombinedDPS or 0), "CombinedDPS"
end

local function pickStats(out, names)
	local res = {}
	for _, name in ipairs(names or {}) do
		local v = out[name]
		if isFinite(v) or type(v) == "boolean" or type(v) == "string" then res[name] = v end
	end
	return res
end

-- Apply config values, character level and/or replacement items temporarily, recalculate, run fn(),
-- then restore everything exactly (config input, level, active item set, modified flags) and recalculate.
-- items: { {item=, slot=}, ... } replace those slots on top of the current gear.
local function withTemporaryState(build, opts, fn)
	local itemsTab, configTab = build.itemsTab, build.configTab
	local saved = {
		input = copyTable(configTab.input),
		level = build.characterLevel, levelAuto = build.characterLevelAutoMode,
		setId = itemsTab.activeItemSetId,
		-- named fields: a positional table with nil holes would lose values through unpack()
		flags = { items = itemsTab.modFlag, config = configTab.modFlag, build = build.modFlag,
			skills = build.skillsTab.modFlag, spec = build.spec.modFlag },
	}
	local newSet, added = nil, {}
	local results = { pcall(function()
		if opts.config and next(opts.config) then h.applyConfigValues(build, opts.config) end
		if opts.level then
			build.characterLevel = math.floor(h.clampNumber(opts.level, 1, 100, "level"))
			build.characterLevelAutoMode = false
		end
		if opts.items and #opts.items > 0 then
			-- Scratch item set = current gear with the given slots replaced
			newSet = itemsTab:NewItemSet(nil, "pob-mcp scratch")
			for slotName, slot in pairs(itemsTab.slots) do
				if not slot.nodeId and newSet[slotName] then
					newSet[slotName].selItemId = slot.selItemId
					newSet[slotName].active = slot.active
				end
			end
			for _, a in ipairs(opts.items) do
				itemsTab:AddItem(a.item, true)
				t_insert(added, a.item)
				newSet[a.slot] = { selItemId = a.item.id, active = true }
			end
			itemsTab:SetActiveItemSet(newSet.id, true)
		end
		-- Only the main output: what fn() reads. The full recalculation below restores everything else.
		h.recalcMainOnly(build)
		return fn()
	end) }
	-- Restore
	if newSet then
		itemsTab:SetActiveItemSet(saved.setId, true)
		for _, item in ipairs(added) do itemsTab:DeleteItem(item, true) end
		for i, id in ipairs(itemsTab.itemSetOrderList) do
			if id == newSet.id then itemsTab:DeleteItemSet(id, i) break end
		end
		itemsTab:PopulateSlots()
	end
	for k in pairs(configTab.input) do configTab.input[k] = nil end
	for k, v in pairs(saved.input) do configTab.input[k] = v end
	build.characterLevel, build.characterLevelAutoMode = saved.level, saved.levelAuto
	build.controls.characterLevel:SetText(build.characterLevel)
	configTab:UpdateControls()
	-- Recalculate the restored state now (the next command must not see the temporary one), and do the rest of
	-- what PoB's frame would do for buildFlag here, so the frame doesn't run the same full recalculation again
	recalcNow(build)
	build.buildFlag = false
	build.outputRevision = build.outputRevision + 1
	build:RefreshStatList()
	local f = saved.flags
	itemsTab.modFlag, configTab.modFlag, build.modFlag, build.skillsTab.modFlag, build.spec.modFlag =
		f.items, f.config, f.build, f.skills, f.spec
	if not results[1] then error(results[2], 0) end
	return unpack(results, 2, table.maxn(results))
end
h.withTemporaryState = withTemporaryState

-- Node sets for the misc calculator, as PoB's tree tooltips build them:
-- adding a node adds its whole path; removing a node removes everything that depends on it.
local function addNodeSet(spec, refs, override, report)
	for _, ref in ipairs(h.capList(refs or {}, 200, "nodes")) do
		local node = h.resolveNode(spec, ref)
		if spec.allocNodes[node.id] then
			t_insert(report, { id = node.id, name = node.dn, note = "already allocated" })
		elseif not node.path then
			Fail("UNREACHABLE", s_format("%s (%d) cannot be reached from the current tree", tostring(node.dn), node.id))
		else
			override.addNodes = override.addNodes or {}
			for _, n in ipairs(node.path) do override.addNodes[n] = true end
			t_insert(report, { id = node.id, name = node.dn, pathCost = #node.path })
		end
	end
end

local function removeNodeSet(spec, refs, override, report)
	for _, ref in ipairs(h.capList(refs or {}, 200, "nodes")) do
		local node = h.resolveNode(spec, ref)
		if not spec.allocNodes[node.id] then
			t_insert(report, { id = node.id, name = node.dn, note = "not allocated" })
		else
			override.removeNodes = override.removeNodes or {}
			local removed = 0
			for _, n in ipairs(node.depends or { node }) do
				override.removeNodes[n] = true
				override.removeNodes[n.id] = true
				removed = removed + 1
			end
			t_insert(report, { id = node.id, name = node.dn, nodesRemoved = removed })
		end
	end
end

local function countSet(set)
	local n = 0
	for k in pairs(set or {}) do if type(k) == "table" then n = n + 1 end end
	return n
end

---------------------------------------------------------------------------
-- build_simulate: try changes without applying them
---------------------------------------------------------------------------

function api.build_simulate(args)
	local build = currentBuild()
	local spec, itemsTab = build.spec, build.itemsTab
	local override, applied = {}, {}

	if args.addNodes then applied.addNodes = {}; addNodeSet(spec, args.addNodes, override, applied.addNodes) end
	if args.removeNodes then applied.removeNodes = {}; removeNodeSet(spec, args.removeNodes, override, applied.removeNodes) end
	if override.addNodes then applied.pointsAdded = countSet(override.addNodes) end

	for _, slotName in ipairs(args.toggle or {}) do
		local slot = itemsTab.slots[slotName] or Fail("BAD_ARGS", "no slot " .. tostring(slotName))
		local item = slot.selItemId ~= 0 and itemsTab.items[slot.selItemId] or Fail("BAD_ARGS", slotName .. " is empty")
		local key = slotName:match("^Flask") and "toggleFlask" or slotName:match("^Charm") and "toggleCharm"
			or Fail("BAD_ARGS", "toggle works on Flask and Charm slots")
		if override[key] then Fail("BAD_ARGS", "only one flask and one charm can be toggled per what-if") end
		override[key] = item
		applied.toggled = applied.toggled or {}
		t_insert(applied.toggled, { slot = slotName, item = strip(item.title or item.name), nowActive = not slot.active })
	end

	local assigned, unsupported = {}, {}
	if args.equip then
		local items, errors = h.parseItems(args.equip)
		if #items == 0 then Fail("BAD_ARGS", "no items could be parsed from equip text") end
		local unassigned
		assigned, unassigned = h.assignSlots(itemsTab, items, args.slots)
		if #unassigned > 0 then
			local names = {}
			for _, u in ipairs(unassigned) do t_insert(names, strip(u.item.title or u.item.name) .. " (" .. u.reason .. ")") end
			Fail("BAD_ARGS", "could not place: " .. table.concat(names, "; "))
		end
		applied.equip = {}
		for _, a in ipairs(assigned) do
			t_insert(applied.equip, { slot = a.slot, item = strip(a.item.title or a.item.name) })
			local lines = h.unsupportedLines(a.item)
			if lines then t_insert(unsupported, { slot = a.slot, lines = lines }) end
		end
		if #errors > 0 then applied.parseErrors = errors end
	end

	local config = args.config or {}
	if args.act then for k, v in pairs(h.actAssumptions(args.act)) do if config[k] == nil then config[k] = v end end end
	local needsTemp = next(config) ~= nil or args.level ~= nil or #assigned > 1
	if next(config) then applied.config = config end
	if args.level then applied.level = args.level end
	if not next(applied) then Fail("BAD_ARGS", "nothing to try: pass addNodes, removeNodes, equip, toggle, config, act or level") end

	-- The calculator's own base output is what calcFunc({}, true) would compute again
	local calcFunc, beforeOut = build.calcsTab:GetMiscCalculator()
	local before = headlineOf(beforeOut, build.characterLevel)
	local beforeStats = pickStats(beforeOut, args.stats)

	local after, afterStats
	if needsTemp then
		after, afterStats = withTemporaryState(build, { config = config, level = args.level, items = assigned }, function()
			local out = build.calcsTab:GetMiscCalculator()(override, true)
			return headlineOf(out, build.characterLevel), pickStats(out, args.stats)
		end)
	else
		if assigned[1] then override.repItem, override.repSlotName = assigned[1].item, assigned[1].slot end
		local out = calcFunc(override, true)
		after, afterStats = headlineOf(out, build.characterLevel), pickStats(out, args.stats)
	end

	local res = { applied = applied, changes = diffPct(before, after) }
	if args.stats then
		res.stats = {}
		for _, name in ipairs(args.stats) do
			res.stats[name] = { before = beforeStats[name], after = afterStats[name], pct = pctChange(beforeStats[name], afterStats[name]) }
		end
	end
	if #unsupported > 0 then
		res.unsupportedLines = unsupported
		res.unsupportedNote = "PoB could not read these lines, so they are not in the result."
	end
	if override.addNodes and build.characterLevelAutoMode then
		res.note = "Character level is kept at " .. build.characterLevel .. "; auto-level from the extra points is not simulated."
	end
	return res
end

---------------------------------------------------------------------------
-- affix_rank: what one typical roll of each affix is worth to this build
---------------------------------------------------------------------------

-- One typical high-tier roll per affix (PoE2 wording). Each is measured as an extra line on a jewellery
-- slot, so local-mod rules (weapon/armour "increased" lines) don't apply.
local PROBES = {
	-- defence
	{ id = "life", label = "+# to maximum Life", group = "defence", line = "+80 to maximum Life" },
	{ id = "life-inc", label = "#% increased maximum Life", group = "defence", line = "8% increased maximum Life" },
	{ id = "es", label = "+# to maximum Energy Shield", group = "defence", line = "+50 to maximum Energy Shield" },
	{ id = "es-inc", label = "#% increased maximum Energy Shield", group = "defence", line = "20% increased maximum Energy Shield" },
	{ id = "armour", label = "+# to Armour", group = "defence", line = "+100 to Armour" },
	{ id = "armour-inc", label = "#% increased Armour", group = "defence", line = "25% increased Armour" },
	{ id = "evasion", label = "+# to Evasion Rating", group = "defence", line = "+100 to Evasion Rating" },
	{ id = "evasion-inc", label = "#% increased Evasion Rating", group = "defence", line = "25% increased Evasion Rating" },
	{ id = "fire-res", label = "+#% to Fire Resistance", group = "defence", line = "+30% to Fire Resistance", resist = "FireResist" },
	{ id = "cold-res", label = "+#% to Cold Resistance", group = "defence", line = "+30% to Cold Resistance", resist = "ColdResist" },
	{ id = "light-res", label = "+#% to Lightning Resistance", group = "defence", line = "+30% to Lightning Resistance", resist = "LightningResist" },
	{ id = "chaos-res", label = "+#% to Chaos Resistance", group = "defence", line = "+20% to Chaos Resistance", resist = "ChaosResist" },
	{ id = "all-ele-res", label = "+#% to all Elemental Resistances", group = "defence", line = "+12% to all Elemental Resistances", resist = "FireResist" },
	{ id = "mana", label = "+# to maximum Mana", group = "defence", line = "+80 to maximum Mana" },
	{ id = "str", label = "+# to Strength", group = "defence", line = "+20 to Strength" },
	{ id = "dex", label = "+# to Dexterity", group = "defence", line = "+20 to Dexterity" },
	{ id = "int", label = "+# to Intelligence", group = "defence", line = "+20 to Intelligence" },
	{ id = "all-attr", label = "+# to all Attributes", group = "defence", line = "+10 to all Attributes" },
	{ id = "spirit", label = "+# to Spirit", group = "defence", line = "+30 to Spirit" },
	-- offence
	{ id = "lvl-spell", label = "+# to Level of all Spell Skills", group = "offence", line = "+1 to Level of all Spell Skills" },
	{ id = "lvl-melee", label = "+# to Level of all Melee Skills", group = "offence", line = "+1 to Level of all Melee Skills" },
	{ id = "lvl-proj", label = "+# to Level of all Projectile Skills", group = "offence", line = "+1 to Level of all Projectile Skills" },
	{ id = "lvl-minion", label = "+# to Level of all Minion Skills", group = "offence", line = "+1 to Level of all Minion Skills" },
	{ id = "spell-dmg", label = "#% increased Spell Damage", group = "offence", line = "25% increased Spell Damage" },
	{ id = "attack-dmg", label = "#% increased Attack Damage", group = "offence", line = "25% increased Attack Damage" },
	{ id = "phys-dmg", label = "#% increased Physical Damage", group = "offence", line = "25% increased Physical Damage" },
	{ id = "ele-dmg", label = "#% increased Elemental Damage", group = "offence", line = "25% increased Elemental Damage" },
	{ id = "fire-dmg", label = "#% increased Fire Damage", group = "offence", line = "25% increased Fire Damage" },
	{ id = "cold-dmg", label = "#% increased Cold Damage", group = "offence", line = "25% increased Cold Damage" },
	{ id = "light-dmg", label = "#% increased Lightning Damage", group = "offence", line = "25% increased Lightning Damage" },
	{ id = "chaos-dmg", label = "#% increased Chaos Damage", group = "offence", line = "25% increased Chaos Damage" },
	{ id = "proj-dmg", label = "#% increased Projectile Damage", group = "offence", line = "20% increased Projectile Damage" },
	{ id = "area-dmg", label = "#% increased Area Damage", group = "offence", line = "20% increased Area Damage" },
	{ id = "dot", label = "#% increased Damage over Time", group = "offence", line = "20% increased Damage over Time" },
	{ id = "cast-speed", label = "#% increased Cast Speed", group = "offence", line = "12% increased Cast Speed" },
	{ id = "attack-speed", label = "#% increased Attack Speed", group = "offence", line = "8% increased Attack Speed" },
	{ id = "skill-speed", label = "#% increased Skill Speed", group = "offence", line = "8% increased Skill Speed" },
	{ id = "crit-chance", label = "#% increased Critical Hit Chance", group = "offence", line = "25% increased Critical Hit Chance" },
	{ id = "crit-bonus", label = "#% increased Critical Damage Bonus", group = "offence", line = "25% increased Critical Damage Bonus" },
	{ id = "add-phys", label = "Adds # to # Physical Damage to Attacks", group = "offence", line = "Adds 6 to 10 Physical Damage to Attacks" },
	{ id = "add-fire", label = "Adds # to # Fire Damage to Attacks", group = "offence", line = "Adds 10 to 18 Fire Damage to Attacks" },
	{ id = "add-cold", label = "Adds # to # Cold Damage to Attacks", group = "offence", line = "Adds 9 to 15 Cold Damage to Attacks" },
	{ id = "add-light", label = "Adds # to # Lightning Damage to Attacks", group = "offence", line = "Adds 2 to 30 Lightning Damage to Attacks" },
	{ id = "extra-fire", label = "Gain #% of Damage as Extra Fire Damage", group = "offence", line = "Gain 8% of Damage as Extra Fire Damage" },
	{ id = "pen-ele", label = "Damage Penetrates #% Elemental Resistances", group = "offence", line = "Damage Penetrates 8% Elemental Resistances" },
	{ id = "minion-dmg", label = "Minions deal #% increased Damage", group = "offence", line = "Minions deal 25% increased Damage" },
	{ id = "minion-life", label = "Minions have #% increased maximum Life", group = "defence", line = "Minions have 20% increased maximum Life" },
	{ id = "totem-dmg", label = "#% increased Totem Damage", group = "offence", line = "25% increased Totem Damage" },
	{ id = "ailment-mag", label = "#% increased Magnitude of Ailments you inflict", group = "offence", line = "20% increased Magnitude of Ailments you inflict" },
}

local CARRIER_SLOTS = { "Amulet", "Ring 1", "Ring 2", "Belt" }

function api.affix_rank(args)
	local build = currentBuild()
	local itemsTab = build.itemsTab
	local slotName = args.slot
	local baseItem
	if slotName then
		local slot = itemsTab.slots[slotName] or Fail("BAD_ARGS", "no slot " .. slotName)
		baseItem = slot.selItemId ~= 0 and itemsTab.items[slot.selItemId] or nil
	else
		for _, name in ipairs(CARRIER_SLOTS) do
			local slot = itemsTab.slots[name]
			if slot and slot.selItemId ~= 0 and itemsTab.items[slot.selItemId] then
				slotName, baseItem = name, itemsTab.items[slot.selItemId]
				break
			end
		end
		slotName = slotName or "Amulet"
	end
	local raw = baseItem and baseItem:BuildRaw() or "Rarity: RARE\nProbe Carrier\nCrimson Amulet"
	local carrier = construct("Item", raw)
	if not carrier.base then Fail("INTERNAL", "could not rebuild the item in " .. slotName) end
	local baseUnsupported = #(h.unsupportedLines(carrier) or {})

	local probes = {}
	if args.lines then
		for i, line in ipairs(h.capList(args.lines, 200, "lines")) do
			line = (tostring(line):gsub("[\r\n]+", " ")) -- one mod line each: no injected item fields
			t_insert(probes, { id = "custom" .. i, label = line, group = "custom", line = line })
		end
	else
		for _, p in ipairs(PROBES) do
			if args.focus ~= "defence" or p.group == "defence" then
				if args.focus ~= "dps" or p.group == "offence" then t_insert(probes, p) end
			end
		end
	end

	local calcFunc = build.calcsTab:GetMiscCalculator()
	local baseOut = calcFunc({ repItem = carrier, repSlotName = slotName }, true)
	local baseDps, dpsMetric = dpsOf(baseOut)
	local baseEhp = baseOut.TotalEHP or 0
	local results = { measured = {}, noEffect = {}, capped = {}, unrecognised = {} }
	local idx = 1

	return Defer(function()
		-- Spread the probes over frames so the PoB window stays responsive
		local started = GetTime()
		while idx <= #probes and GetTime() - started < FRAME_BUDGET_MS do
			local p = probes[idx]
			idx = idx + 1
			local item = construct("Item", raw .. "\n" .. p.line)
			if not item.base or #(h.unsupportedLines(item) or {}) > baseUnsupported then
				t_insert(results.unrecognised, p.label)
			else
				local out = calcFunc({ repItem = item, repSlotName = slotName }, true)
				local dps = dpsOf(out)
				local dpsPct = pctChange(baseDps, dps) or 0
				local ehpPct = pctChange(baseEhp, out.TotalEHP or 0) or 0
				if math.abs(dpsPct) < 0.05 and math.abs(ehpPct) < 0.05 then
					local r = p.resist
					if r and (out[r .. "Total"] or 0) > (baseOut[r .. "Total"] or 0) and out[r] == baseOut[r] then
						t_insert(results.capped, p.label)
					else
						t_insert(results.noEffect, p.label)
					end
				else
					t_insert(results.measured, { affix = p.label, line = p.line, group = p.group, dpsPct = dpsPct, ehpPct = ehpPct })
				end
			end
		end
		if idx <= #probes then return false end
		local focus = args.focus or "both"
		t_sort(results.measured, function(a, b)
			local ka = focus == "dps" and a.dpsPct or focus == "defence" and a.ehpPct or (a.dpsPct + a.ehpPct)
			local kb = focus == "dps" and b.dpsPct or focus == "defence" and b.ehpPct or (b.dpsPct + b.ehpPct)
			return ka > kb
		end)
		return true, {
			carrierSlot = slotName,
			baseline = { dps = round(baseDps, 1), dpsMetric = dpsMetric, ehp = round(baseEhp, 0) },
			ranked = results.measured,
			cappedAlready = #results.capped > 0 and results.capped or nil,
			noEffect = #results.noEffect > 0 and results.noEffect or nil,
			notUnderstoodByPoB = #results.unrecognised > 0 and results.unrecognised or nil,
			note = "Each row adds ONE typical high-tier roll (the 'line') to the " .. slotName .. " and shows the % change in "
				.. dpsMetric .. " and EHP under the current configuration. Compare rows; they are not per-point values. "
				.. "Stats outside DPS and EHP (movement speed, recovery, mana sustain) don't show here.",
		}
	end, 120000)
end

---------------------------------------------------------------------------
-- Tree: allocate several targets with shared paths
---------------------------------------------------------------------------

-- Passive and ascendancy points in use, as PoB counts them
local function pointCounts(spec)
	local used, ascUsed = spec:CountAllocNodes()
	return used or 0, ascUsed or 0
end

-- Allocate targets one at a time, each time taking the one that is currently cheapest to reach. PoB rebuilds
-- every node's path after each allocation, so later targets path from everything allocated so far.
local function allocateGreedy(spec, targets)
	local remaining, order, unreachable = {}, {}, {}
	for _, n in ipairs(targets) do
		if not spec.allocNodes[n.id] then t_insert(remaining, n) end
	end
	while #remaining > 0 do
		local bestI, bestCost
		for i, n in ipairs(remaining) do
			if n.path and (not bestCost or #n.path < bestCost) then bestI, bestCost = i, #n.path end
		end
		if not bestI then
			for _, n in ipairs(remaining) do t_insert(unreachable, { id = n.id, name = n.dn }) end
			break
		end
		local n = table.remove(remaining, bestI)
		spec:AllocNode(n)
		t_insert(order, { id = n.id, name = n.dn, pathCost = bestCost })
	end
	return order, unreachable
end

local function allocateInOrder(spec, targets)
	for _, n in ipairs(targets) do
		if not spec.allocNodes[n.id] and n.path then spec:AllocNode(n) end
	end
end

-- Allocate passive nodes, sharing paths between targets: always the target that is currently cheapest to reach
-- first. Never costs more than allocating in the given order, often less. preview=true only reports.
function api.tree_allocate(args)
	local build = currentBuild()
	local spec = build.spec
	local targets, alreadyAllocated = {}, {}
	for _, ref in ipairs(h.capList(args.nodes or {}, 200, "nodes")) do
		local node = h.resolveNode(spec, ref)
		if spec.allocNodes[node.id] then
			t_insert(alreadyAllocated, { id = node.id, name = node.dn })
		else
			t_insert(targets, node)
		end
	end
	if #targets == 0 and #alreadyAllocated == 0 then Fail("BAD_ARGS", "pass nodes: names or ids") end
	local startUsed, startAsc = pointCounts(spec)
	local undoState = spec:CreateUndoState()
	local specFlag = spec.modFlag

	-- Cost if allocated one by one in the order given, for comparison. Every allocation and restore rebuilds
	-- the tree's paths, so skip it for a single target, where both orders are the same.
	local naiveUsed
	if #targets > 1 then
		allocateInOrder(spec, targets)
		naiveUsed = pointCounts(spec)
		spec:RestoreUndoState(undoState)
	end

	local order, unreachable = allocateGreedy(spec, targets)
	local used, asc = pointCounts(spec)
	naiveUsed = naiveUsed or used
	local res = {
		allocated = order,
		alreadyAllocated = #alreadyAllocated > 0 and alreadyAllocated or nil,
		unreachable = #unreachable > 0 and unreachable or nil,
		pointsSpent = used - startUsed, ascendancyPointsSpent = asc - startAsc,
		pointsSavedBySharingPaths = (naiveUsed - startUsed) - (used - startUsed),
	}
	if #order == 0 then
		spec.modFlag = specFlag
		return res
	end
	if args.preview then
		-- Measure the result with the what-if calculator, then put the tree back exactly
		-- Attribute nodes on the path got their attribute (e.g. +5 Strength) by PoB rewriting the tree node in
		-- place; the restore below rewrites it back. spec.hashOverrides holds a separate copy with the choice.
		local newNodes = {}
		for id, node in pairs(spec.allocNodes) do newNodes[id] = spec.hashOverrides[id] or node end
		spec:RestoreUndoState(undoState)
		spec.modFlag = specFlag
		local override = { addNodes = {} }
		for id, node in pairs(newNodes) do
			if not spec.allocNodes[id] then override.addNodes[node] = true end
		end
		local calcFunc, base = build.calcsTab:GetMiscCalculator()
		local after = calcFunc(override, true)
		res.preview = true
		res.changes = diffPct(headlineOf(base, build.characterLevel), headlineOf(after, build.characterLevel))
		return res
	end
	spec:AddUndoState()
	h.reveal(build, args, "TREE")
	local before = headline(build)
	return h.afterRecalc(build, before, res)
end

---------------------------------------------------------------------------
-- Snapshots and edit batches
---------------------------------------------------------------------------

local function buildXml(build)
	local xml = build:SaveDB("pob-mcp")
	if not xml then Fail("INTERNAL", "PoB could not serialise the build") end
	return xml
end

-- Replace the open build's state with the given XML, keeping its file and name (like the Import tab's
-- "import to current build"). The build is then marked unsaved.
local function restoreXml(build, xml)
	local dbFileName, buildName, viewMode = build.dbFileName, build.buildName, build.viewMode
	-- In dev mode, Shutdown() autosaves the build to its file; this replacement must never write the file
	build.abortSave = true
	build:Shutdown()
	build:Init(dbFileName, buildName, xml, false)
	build.viewMode = viewMode
	build.modFlag = true
	build.buildFlag = true
end

local function snapshotDir()
	local dir = (os.getenv("APPDATA") or ".") .. "/pob-mcp/snapshots"
	MakeDir(dir)
	return dir
end

local function safeName(s)
	return (tostring(s):gsub("[^%w%-_ ]", "_"):gsub("^%s+", ""):gsub("%s+$", ""))
end

local dkjson = require("dkjson")

local function snapshotIndexPath() return snapshotDir() .. "/index.json" end

local function loadSnapshotIndex()
	local f = io.open(snapshotIndexPath(), "r")
	if not f then return {} end
	local data = dkjson.decode(f:read("*a") or "") or {}
	f:close()
	return data
end

local function saveSnapshotIndex(index)
	local f = io.open(snapshotIndexPath(), "w")
	if not f then Fail("INTERNAL", "cannot write the snapshot index") end
	f:write(dkjson.encode(index, { indent = true }))
	f:close()
end

local function buildKey(build)
	return build.dbFileName or ("unsaved:" .. tostring(build.buildName))
end

local function createSnapshot(build, name)
	local index = loadSnapshotIndex()
	local key = buildKey(build)
	local stamp = os.date("%Y%m%d-%H%M%S")
	local file = snapshotDir() .. "/" .. safeName(build.buildName) .. "-" .. stamp .. "-" .. safeName(name) .. ".xml"
	local f = io.open(file, "w")
	if not f then Fail("INTERNAL", "cannot write " .. file) end
	f:write(buildXml(build))
	f:close()
	local entry = { name = name, build = build.buildName, buildKey = key, file = file, time = os.date("%Y-%m-%d %H:%M:%S"),
		stats = headline(build) }
	t_insert(index, entry)
	saveSnapshotIndex(index)
	return entry
end

function api.snapshot_create(args)
	local build = currentBuild()
	local entry = createSnapshot(build, args.name or "snapshot")
	return { created = { name = entry.name, time = entry.time, build = entry.build } }
end

function api.snapshot_list(args)
	local build = currentBuild(true)
	local key = build and buildKey(build)
	local res = {}
	for _, e in ipairs(loadSnapshotIndex()) do
		if args.all or e.buildKey == key then
			t_insert(res, { name = e.name, build = e.build, time = e.time,
				life = e.stats and e.stats.Life, fullDPS = e.stats and e.stats.FullDPS, level = e.stats and e.stats.Level })
		end
	end
	return { build = build and build.buildName, snapshots = res }
end

function api.snapshot_restore(args)
	local build = currentBuild()
	local key = buildKey(build)
	local found
	for _, e in ipairs(loadSnapshotIndex()) do
		if e.buildKey == key and (e.name == args.name or (args.name == nil and true)) then found = e end
	end
	if not found then Fail("NOT_FOUND", "no snapshot named '" .. tostring(args.name) .. "' for this build (see snapshot_list)") end
	local f = io.open(found.file, "r")
	if not f then Fail("NOT_FOUND", "snapshot file is missing: " .. found.file) end
	local xml = f:read("*a")
	f:close()
	-- Keep the current state too, so restoring can itself be undone
	local backup = createSnapshot(build, "before restoring '" .. found.name .. "'")
	local before = headline(build)
	restoreXml(build, xml)
	return Defer(function()
		local main = launch.main
		local b = main.modes.BUILD
		if main.newMode or b.buildFlag then return false end
		return true, { restored = found.name, from = found.time, backupSnapshot = backup.name, changes = diff(before, headline(b)),
			note = "The build is marked unsaved; save it if you want to keep the restored state." }
	end)
end

local BATCH_COMMANDS = {
	tree_path_to = true, tree_allocate = true, tree_deallocate = true,
	skill_group_add = true, skill_group_edit = true, main_skill_set = true,
	item_add = true, config_set = true, build_set = true,
}

local function isDeferred(v)
	return type(v) == "table" and type(v.fn) == "function" and v.timeoutMs ~= nil
end

local function errText(err)
	if type(err) == "table" and err.code then return err.code .. ": " .. tostring(err.message) end
	return tostring(err)
end

function api.build_edit_batch(args)
	local build = currentBuild()
	local ops = h.capList(args.ops or Fail("BAD_ARGS", "pass ops: [{cmd, args}, ...]"), 100, "ops")
	for i, op in ipairs(ops) do
		if not BATCH_COMMANDS[op.cmd] then
			Fail("BAD_ARGS", s_format("op %d: '%s' can't be batched (allowed: tree_path_to, tree_allocate, tree_deallocate, skill_group_*, main_skill_set, item_add, config_set, build_set)", i, tostring(op.cmd)))
		end
	end
	local atomic = args.atomic ~= false
	local xml = atomic and buildXml(build) or nil
	local before = headline(build)
	local results, i, current = {}, 0, nil

	local function fail(err)
		local msg = s_format("op %d (%s) failed: %s", i, ops[i].cmd, errText(err))
		if atomic then
			restoreXml(build, xml)
			Fail("BATCH_FAILED", msg .. ". The build was restored to its state before the batch.")
		end
		Fail("BATCH_FAILED", msg .. ". Earlier ops stay applied (atomic=false).")
	end

	return Defer(function()
		while true do
			if current then
				local ok, done, res = pcall(current.fn)
				if not ok then fail(done) end
				if not done then return false end
				results[i].result = res
				current = nil
			end
			i = i + 1
			if i > #ops then break end
			local op = ops[i]
			local ok, res = pcall(api[op.cmd], op.args or {})
			if not ok then fail(res) end
			results[i] = { cmd = op.cmd }
			if isDeferred(res) then
				current = res
				return false
			end
			results[i].result = res
		end
		return true, { ops = results, changes = diff(before, headline(build)) }
	end, 300000)
end

---------------------------------------------------------------------------
-- build_issues: severity-ranked problems
---------------------------------------------------------------------------

local SEVERITY = { critical = 1, warning = 2, info = 3 }

local function checkIssues(build)
	local out = outputOf(build)
	local issues = {}
	local function add(severity, area, message, detail)
		t_insert(issues, { severity = severity, area = area, message = message, detail = detail })
	end
	-- PoB's own warnings first
	for _, w in ipairs(h.warnings(build)) do add("warning", "pob", w) end

	for _, r in ipairs({ "Fire", "Cold", "Lightning" }) do
		local v, max = out[r .. "Resist"], out[r .. "ResistMax"] or 75
		if isFinite(v) then
			if v < 0 then add("critical", "resistance", s_format("%s resistance is negative (%d%%)", r, v), { value = v, max = max })
			elseif v < max then add("warning", "resistance", s_format("%s resistance %d%% is below its %d%% cap", r, v, max), { value = v, max = max, missing = max - v }) end
		end
	end
	if isFinite(out.ChaosResist) and out.ChaosResist < 0 then
		add("warning", "resistance", s_format("Chaos resistance is negative (%d%%)", out.ChaosResist), { value = out.ChaosResist })
	end
	for _, attr in ipairs({ "Str", "Dex", "Int" }) do
		local have, need = out[attr], out["Req" .. attr]
		if isFinite(have) and isFinite(need) and need > have then
			local src = out["Req" .. attr .. "Item"]
			if type(src) == "table" then src = src.title or src.name or src.nameSpec end
			add("critical", "attributes", s_format("%s requirement %d not met (have %d)", attr, need, have),
				{ need = need, have = have, source = type(src) == "string" and strip(src) or nil })
		end
	end
	for _, pool in ipairs({ "Spirit", "Mana", "Life" }) do
		local unreserved = out[pool .. "Unreserved"]
		if isFinite(unreserved) and unreserved < 0 then
			add("critical", "reservation", s_format("%s is over-reserved by %d", pool, -unreserved), { unreserved = unreserved })
		end
	end
	-- Damage: a 0 DPS main skill usually means the wrong active skill / stat set is selected (e.g. totem placement)
	local dps = dpsOf(out)
	if dps == 0 then
		add("warning", "damage", "The main skill shows no damage. If it is a totem, trap, mine or similar, pick its damaging active skill or stat set with main_skill_set.")
	end
	local pool = (out.Life or 0) + (out.EnergyShield or 0)
	local level = build.characterLevel
	if level >= 20 and pool < level * 25 then
		add("warning", "defence", s_format("Life + Energy Shield (%d) is low for level %d (heuristic: under %d)", pool, level, level * 25),
			{ life = out.Life, energyShield = out.EnergyShield })
	end
	-- Items and gems the character can't use yet
	local itemsTab = build.itemsTab
	for _, slot in ipairs(itemsTab.orderedSlots) do
		local item = (not slot.inactive) and slot.selItemId ~= 0 and itemsTab.items[slot.selItemId]
		if item then
			if item.requirements and item.requirements.level and item.requirements.level > level then
				add("warning", "items", s_format("%s (%s) needs level %d", strip(item.title or item.name), slot.slotName, item.requirements.level),
					{ slot = slot.slotName, levelReq = item.requirements.level })
			end
			local lines = h.unsupportedLines(item)
			if lines then
				add("info", "items", s_format("%s (%s) has %d line(s) PoB can't read; they don't count", strip(item.title or item.name), slot.slotName, #lines),
					{ slot = slot.slotName, lines = lines })
			end
		end
	end
	for gi, group in ipairs(build.skillsTab.socketGroupList) do
		if group.enabled then
			for _, gem in ipairs(group.gemList) do
				if gem.enabled and gem.reqLevel and gem.reqLevel > level then
					add("warning", "gems", s_format("%s level %d needs character level %d", gem.nameSpec, gem.level or 0, gem.reqLevel), { group = gi })
				end
			end
		end
	end
	t_sort(issues, function(a, b) return SEVERITY[a.severity] < SEVERITY[b.severity] end)
	return issues, {
		life = out.Life, energyShield = out.EnergyShield, ehp = out.TotalEHP, dps = round(dps, 1),
		resists = { fire = out.FireResist, cold = out.ColdResist, lightning = out.LightningResist, chaos = out.ChaosResist },
		level = level,
	}
end

function api.build_issues(args)
	local build = currentBuild()
	local issues, summary
	if args.act or args.level then
		local config = args.act and h.actAssumptions(args.act) or nil
		issues, summary = withTemporaryState(build, { config = config, level = args.level }, function() return checkIssues(build) end)
	else
		issues, summary = checkIssues(build)
	end
	local counts = { critical = 0, warning = 0, info = 0 }
	for _, i in ipairs(issues) do counts[i.severity] = counts[i.severity] + 1 end
	local penalty = build.configTab.input.resistancePenalty
	return {
		assumptions = { act = args.act, level = args.level or build.characterLevel,
			resistancePenalty = args.act and h.actAssumptions(args.act).resistancePenalty or penalty or "PoB default (endgame)" },
		counts = counts, issues = issues, summary = summary,
	}
end

---------------------------------------------------------------------------
-- Build import / export (code, link, XML)
---------------------------------------------------------------------------

local function decodeCode(code)
	code = code:gsub("%s", "")
	local xml = Inflate(common.base64.decode(code:gsub("-", "+"):gsub("_", "/")))
	if not xml or xml == "" or not xml:find("<PathOfBuilding") then
		Fail("BAD_ARGS", "that doesn't look like a Path of Building (PoE2) build code")
	end
	return xml
end

-- Check that text is a PoB (PoE2) build before handing it to PoB: on bad XML PoB shows a modal error box
-- in the user's window and leaves a broken empty build open.
local function validateBuildXml(xml)
	if type(xml) ~= "string" or xml == "" then Fail("BAD_ARGS", "empty build XML") end
	local ok, parsed = pcall(common.xml.ParseXML, xml)
	local root = ok and type(parsed) == "table" and parsed[1]
	if not root or root.elem ~= "PathOfBuilding2" then
		Fail("BAD_ARGS", "not a Path of Building (PoE2) build: the XML needs a PathOfBuilding2 root element")
	end
	for _, child in ipairs(root) do
		if type(child) == "table" and child.elem == "Build" then return end
	end
	Fail("BAD_ARGS", "not a Path of Building (PoE2) build: no <Build> element")
end

local function loadXmlAsNewBuild(xml, name)
	validateBuildXml(xml)
	launch.main:SetMode("BUILD", false, name, xml)
	return Defer(function()
		local main = launch.main
		if main.newMode or main.mode ~= "BUILD" then return false end
		local b = main.modes.BUILD
		if b.buildFlag or b.buildName ~= name then return false end
		b.viewMode = "TREE"
		return true, { loaded = name, build = api.state().build,
			note = "The imported build is not saved yet; use build_save(saveAs=...) to keep it." }
	end)
end

function api.build_import(args)
	h.guardUnsaved(currentBuild(true), args.onUnsaved)
	local name = args.name or "Imported build"
	if args.xml then
		return loadXmlAsNewBuild(args.xml, name)
	elseif args.code then
		return loadXmlAsNewBuild(decodeCode(args.code), name)
	elseif args.url then
		-- Exact https host allowlist first: some of PoB's own link patterns aren't anchored (Rentry's matches
		-- "http://anything/?rentry.co/x"), which would let a link make PoB fetch an arbitrary URL.
		local host = tostring(args.url):match("^https://([%w%.%-]+)/")
		local ALLOWED_HOSTS = { ["pobb.in"] = true, ["maxroll.gg"] = true, ["poe.ninja"] = true, ["poe2.ninja"] = true,
			["poe2db.tw"] = true, ["pastebin.com"] = true, ["pastebinp.com"] = true, ["rentry.co"] = true }
		if not host or not ALLOWED_HOSTS[host:lower()] then
			Fail("BAD_ARGS", "links must be https:// on pobb.in, poe.ninja, maxroll.gg, poe2db.tw, pastebin.com or rentry.co")
		end
		local site
		for _, s in ipairs(buildSites.websiteList) do
			if args.url:match(s.matchURL) then site = s break end
		end
		if not site then
			local labels = {}
			for _, s in ipairs(buildSites.websiteList) do t_insert(labels, s.label) end
			Fail("BAD_ARGS", "unsupported link; PoB can import from: " .. table.concat(labels, ", "))
		end
		local state, payload = "downloading", nil
		buildSites.DownloadBuild(args.url, site, function(ok, data)
			if ok then state, payload = "ok", data else state, payload = "failed", data end
		end)
		local loading
		return Defer(function()
			if loading then return loading.fn() end
			if state == "downloading" then return false end
			if state == "failed" then Fail("DOWNLOAD_FAILED", s_format("%s: %s", site.label, tostring(payload))) end
			loading = loadXmlAsNewBuild(decodeCode(payload), args.name or ("Imported from " .. site.label))
			return false
		end, 60000)
	end
	Fail("BAD_ARGS", "pass one of code, url or xml")
end

function api.build_export(args)
	local build = currentBuild()
	local xml = buildXml(build)
	local res = { name = build.buildName }
	if args.format == "xml" then
		res.xml = xml
	else
		res.code = common.base64.encode(Deflate(xml)):gsub("+", "-"):gsub("/", "_")
	end
	return res
end

---------------------------------------------------------------------------
-- Ailments
---------------------------------------------------------------------------

local AILMENTS = { "Ignite", "Poison", "Bleed", "Shock", "Chill", "Freeze", "Electrocute", "Pin", "Stun", "Daze", "CorruptingBlood" }

function api.ailment_stats()
	local build = currentBuild()
	local out = outputOf(build)
	local env = build.calcsTab.mainEnv
	local flags = env and env.player.mainSkill and env.player.mainSkill.activeEffect.statSet.skillFlags or {}
	local res = {}
	for _, name in ipairs(AILMENTS) do
		local values, onYou = {}, {}
		local count, countYou = 0, 0
		for k, v in pairs(out) do
			if type(k) == "string" and k:find(name, 1, true) and isFinite(v) and v ~= 0 then
				if k:sub(1, 4) == "Self" then
					-- Ailments on the player: only interesting when modified from the default 100%
					if v ~= 100 and countYou < 10 then onYou[k] = round(v, 3); countYou = countYou + 1 end
				elseif count < 25 then
					values[k] = round(v, 3)
					count = count + 1
				end
			end
		end
		local inflicts = flags["inflict" .. name] or flags[name:lower()] or nil
		if count > 0 or countYou > 0 or inflicts then
			res[name] = { canInflict = inflicts and true or false, values = count > 0 and values or nil,
				onYou = countYou > 0 and onYou or nil }
		end
	end
	local dps = {}
	for _, k in ipairs({ "TotalDPS", "IgniteDPS", "PoisonDPS", "BleedDPS", "TotalDotDPS", "CombinedDPS", "FullDPS" }) do
		if isFinite(out[k]) then dps[k] = round(out[k], 1) end
	end
	return {
		ailments = res, damage = dps,
		note = "Damaging ailments (Ignite, Poison, Bleed) count in CombinedDPS only when their DPS is above 0 here; "
			.. "non-damaging ones (Shock, Chill, Freeze, Electrocute...) show their chance/magnitude values. "
			.. "Use config_list to set enemy conditions such as 'Is the enemy Shocked?'.",
	}
end

---------------------------------------------------------------------------
-- Anoint ranking
---------------------------------------------------------------------------

function api.anoint_rank(args)
	local build = currentBuild()
	local itemsTab, spec = build.itemsTab, build.spec
	local slotName = args.slot or "Amulet"
	local slot = itemsTab.slots[slotName] or Fail("BAD_ARGS", "no slot " .. slotName)
	local item = slot.selItemId ~= 0 and itemsTab.items[slot.selItemId] or Fail("NO_ITEM", slotName .. " is empty; equip an amulet first")
	if not (item.canBeAnointed or (item.base and item.base.type == "Amulet")) then Fail("BAD_ARGS", "that item can't be anointed") end
	local current = itemsTab:getAnoint(item)
	local raw = item:BuildRaw()

	local candidates = {}
	for _, node in pairs(spec.nodes) do
		if node.recipe and #node.recipe >= 1 and node.dn and not spec.allocNodes[node.id] then
			t_insert(candidates, node)
		end
	end
	t_sort(candidates, function(a, b) return a.dn < b.dn end)

	local calcFunc, baseOut = build.calcsTab:GetMiscCalculator()
	local baseDps, dpsMetric = dpsOf(baseOut)
	local baseEhp = baseOut.TotalEHP or 0
	local measured, idx = {}, 1
	-- Notables with the same modifiers (node.modKey) give the same result, as PoB's own node-power pass
	-- assumes. That includes the ~100 whose stats PoB doesn't model (empty modKey), which share one calculation.
	local byModKey = {}

	return Defer(function()
		local started = GetTime()
		while idx <= #candidates and GetTime() - started < FRAME_BUDGET_MS do
			local node = candidates[idx]
			idx = idx + 1
			local key = node.modKey or ""
			local cached = byModKey[key]
			if not cached then
				local copy = construct("Item", raw)
				while #copy.enchantModLines > 0 do table.remove(copy.enchantModLines, 1) end
				t_insert(copy.enchantModLines, 1, { enchant = true, line = "Allocates " .. node.dn })
				copy:BuildAndParseRaw()
				local out = calcFunc({ repItem = copy, repSlotName = slotName }, true)
				cached = { pctChange(baseDps, dpsOf(out)) or 0, pctChange(baseEhp, out.TotalEHP or 0) or 0 }
				byModKey[key] = cached
			end
			local dpsPct, ehpPct = cached[1], cached[2]
			if math.abs(dpsPct) >= 0.05 or math.abs(ehpPct) >= 0.05 then
				local recipe = {}
				for _, r in ipairs(node.recipe) do t_insert(recipe, (tostring(r):gsub("Distilled", ""):gsub("^%s+", ""))) end
				t_insert(measured, { notable = node.dn, id = node.id, dpsPct = dpsPct, ehpPct = ehpPct, recipe = recipe, stats = node.sd })
			end
		end
		if idx <= #candidates then return false end
		local focus = args.focus or "dps"
		t_sort(measured, function(a, b)
			local ka = focus == "dps" and a.dpsPct or focus == "defence" and a.ehpPct or (a.dpsPct + a.ehpPct)
			local kb = focus == "dps" and b.dpsPct or focus == "defence" and b.ehpPct or (b.dpsPct + b.ehpPct)
			return ka > kb
		end)
		local limit = args.limit or 15
		while #measured > limit do table.remove(measured) end
		return true, {
			slot = slotName, item = strip(item.title or item.name), currentAnoint = current[1],
			candidatesTried = #candidates, baseline = { dps = round(baseDps, 1), dpsMetric = dpsMetric, ehp = round(baseEhp, 0) },
			ranked = measured,
			note = "Each row replaces the current anoint with that notable (% change vs. the amulet as it is now). "
				.. "Notables already allocated on the tree are skipped.",
		}
	end, 300000)
end

end
