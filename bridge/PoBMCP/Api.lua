-- pob-mcp API: command handlers. Runs on PoB's main thread, inside the GUI.
-- Returns a constructor taking the bridge module (for Defer/Fail/log) and returning { cmd = handler }.
-- Reloadable at runtime with the "reload" command.

return function(bridge)

local Defer, Fail, log = bridge.Defer, bridge.Fail, bridge.log
local t_insert, t_sort, s_format = table.insert, table.sort, string.format

local api = {}

---------------------------------------------------------------------------
-- Helpers
---------------------------------------------------------------------------

local function strip(s)
	if s == nil then return nil end
	return (StripEscapes(tostring(s)):gsub("^%s+", ""):gsub("%s+$", ""))
end

local function isFinite(v)
	return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
end

-- Create a PoB object. PoB 0.25 builds objects with new("Item"):Item(raw) and rejects arguments passed to
-- new(); older releases took the arguments in new("Item", raw). Use whichever this PoB has.
local function construct(className, ...)
	local class = common.classes and common.classes[className]
	if class and type(rawget(class, className)) == "function" then
		local object = new(className)
		return object[className](object, ...)
	end
	return new(className, ...)
end

-- Input hardening: every number from a client goes through this, so NaN, infinities and absurd values
-- can't reach PoB's calculations.
local function clampNumber(v, lo, hi, what)
	v = tonumber(v)
	if not v or v ~= v then Fail("BAD_ARGS", tostring(what) .. " must be a number") end
	return math.max(lo, math.min(hi, v))
end

local function capList(list, max, what)
	if type(list) ~= "table" then return list end
	if #list > max then Fail("BAD_ARGS", s_format("too many %s (%d, max %d)", what, #list, max)) end
	return list
end

-- Build names become file names: keep them inside the build folder and away from Windows device names
local RESERVED_NAMES = { CON = true, PRN = true, AUX = true, NUL = true }
for i = 1, 9 do RESERVED_NAMES["COM" .. i] = true; RESERVED_NAMES["LPT" .. i] = true end
local function safeBuildName(name)
	name = tostring(name or ""):gsub("[%c\\/:%*%?\"<>|]", "_"):gsub("^[%s%.]+", ""):gsub("[%s%.]+$", "")
	if name == "" then Fail("BAD_ARGS", "the build name is empty") end
	if #name > 100 then Fail("BAD_ARGS", "the build name is too long (max 100 characters)") end
	if RESERVED_NAMES[name:upper():match("^([^%.]*)")] then Fail("BAD_ARGS", "'" .. name .. "' is a reserved Windows device name") end
	return name
end

local function currentBuild(allowMissing)
	local main = launch.main
	if main and main.mode == "BUILD" and not main.newMode then
		return main.modes.BUILD
	end
	if allowMissing then return nil end
	Fail("NO_BUILD", "No build is open in Path of Building (it is on the build list screen).")
end

local VIEW_MODES = { TREE = true, SKILLS = true, ITEMS = true, CALCS = true, CONFIG = true, NOTES = true, PARTY = true, IMPORT = true }

local function reveal(build, args, viewMode)
	if args.reveal ~= false and viewMode then
		build.viewMode = viewMode
	end
end

-- Headline stats used for change deltas and summaries
local HEADLINE = {
	"Life", "EnergyShield", "Mana", "Spirit", "Ward", "Armour", "Evasion", "TotalEHP",
	"FireResist", "ColdResist", "LightningResist", "ChaosResist",
	"Str", "Dex", "Int", "ReqStr", "ReqDex", "ReqInt",
	"FullDPS", "CombinedDPS", "TotalDPS", "TotalDotDPS", "AverageHit", "Speed", "CritChance",
	"LifeRegenRecovery", "ManaRegenRecovery", "MovementSpeedMod",
}

local function outputOf(build)
	return build.calcsTab.mainOutput or {}
end

local function headlineOf(out, level)
	local res = { Level = level }
	for _, k in ipairs(HEADLINE) do
		local v = out[k]
		if isFinite(v) then res[k] = v end
	end
	if out.Minion then
		for _, k in ipairs({ "Life", "CombinedDPS", "TotalDPS" }) do
			local v = out.Minion[k]
			if isFinite(v) then res["Minion" .. k] = v end
		end
	end
	return res
end

local function headline(build)
	return headlineOf(outputOf(build), build.characterLevel)
end

local function diff(before, after)
	local d = {}
	local seen = {}
	for k, a in pairs(after) do
		seen[k] = true
		local b = before[k]
		if b ~= a then d[k] = { before = b, after = a } end
	end
	for k, b in pairs(before) do
		if not seen[k] then d[k] = { before = b, after = nil } end
	end
	return d
end

-- Mark the build changed, then wait for PoB's own frame to recalculate before reading results.
-- If auto-level moved the character level during that refresh, run one more recalculation so the
-- reported numbers include the new level (the GUI shows them after its next refresh too).
local function afterRecalc(build, before, extra)
	local startRevision = build.outputRevision
	local startLevel = build.characterLevel
	local reran = false
	build.buildFlag = true
	return Defer(function()
		if build.buildFlag or build.outputRevision == startRevision then
			return false
		end
		if not reran and build.characterLevel ~= startLevel then
			reran = true
			startRevision = build.outputRevision
			build.buildFlag = true
			return false
		end
		local res = extra or {}
		res.changes = diff(before, headline(build))
		return true, res
	end)
end

-- Run a recalculation synchronously (used for temporary what-if states that are restored before replying)
local function recalcNow(build)
	build.configTab:BuildModList()
	wipeGlobalCache()
	build.calcsTab:BuildOutput()
end

-- Cheaper variant for temporary states that only read the main output (outputOf): BuildOutput also builds the
-- Calcs tab environment and the node/misc calculators, more than twice the work. The caller must run
-- recalcNow (or let PoB's frame recalculate) after restoring the real state.
local function recalcMainOnly(build)
	local calcsTab = build.calcsTab
	build.configTab:BuildModList()
	wipeGlobalCache()
	for _, node in pairs(build.spec.nodes) do
		node.finalModList = node.modList -- as BuildOutput does before its main pass
	end
	calcsTab.mainEnv = calcsTab.calcs.buildOutput(build, "MAIN")
	calcsTab.mainOutput = calcsTab.mainEnv.player.output
end

local function modLines(item, list)
	local out = {}
	for _, modLine in ipairs(list or {}) do
		if item:CheckModLineVariant(modLine) and modLine.line then
			local text = strip(modLine.line)
			if text ~= "" then t_insert(out, text) end
		end
	end
	return out
end

-- Lines PoB could not (fully) parse: modLine.extra is the unread text. These count for nothing in
-- PoB's calculations, so they must be reported rather than silently dropped.
local MOD_LINE_LISTS = { "implicitModLines", "explicitModLines", "runeModLines", "enchantModLines" }
local function unsupportedLines(item)
	local res = {}
	for _, listName in ipairs(MOD_LINE_LISTS) do
		for _, modLine in ipairs(item[listName] or {}) do
			if modLine.extra and item:CheckModLineVariant(modLine) then
				local line = strip((modLine.line or ""):gsub("{[^}]*}", ""))
				local unread = strip(tostring(modLine.extra))
				t_insert(res, {
					line = line,
					unread = unread ~= line and unread or nil,
					partlyParsed = (modLine.modList and #modLine.modList > 0) or nil,
				})
			end
		end
	end
	return #res > 0 and res or nil
end

local function itemSummary(item, full)
	if not item then return nil end
	local req = item.requirements or {}
	local s = {
		id = item.id,
		name = strip(item.title or item.name),
		base = item.baseName,
		rarity = item.rarity,
		type = item.type,
		levelReq = req.level,
		attrReq = { str = req.str, dex = req.dex, int = req.int },
		quality = item.quality,
		corrupted = item.corrupted or nil,
		implicits = modLines(item, item.implicitModLines),
		explicits = modLines(item, item.explicitModLines),
		runes = modLines(item, item.runeModLines),
		enchants = modLines(item, item.enchantModLines),
		unsupported = unsupportedLines(item),
	}
	if full then
		s.raw = item.raw
	end
	return s
end

---------------------------------------------------------------------------
-- Status
---------------------------------------------------------------------------

function api.ping()
	return { pong = true, time = GetTime() }
end

function api.state()
	local main = launch.main
	local build = currentBuild(true)
	local res = {
		pob = { version = launch.versionNumber, branch = launch.versionBranch, devMode = launch.devMode or false },
		mode = main and main.mode,
		buildPath = main and main.buildPath,
	}
	if build then
		res.build = {
			name = build.buildName,
			file = build.dbFileName or nil,
			unsaved = build.unsaved or false,
			class = build.spec.curClassName,
			ascendancy = build.spec.curAscendClassName,
			level = build.characterLevel,
			levelAuto = build.characterLevelAutoMode,
			view = build.viewMode,
			treeVersion = build.spec.treeVersion,
		}
	end
	return res
end

---------------------------------------------------------------------------
-- Builds: list / open / new / save
---------------------------------------------------------------------------

local function parseBuildFile(path)
	local f = io.open(path, "r")
	if not f then return nil end
	local text = f:read("*a")
	f:close()
	if not text then return nil end
	local info = {}
	local header = text:match("<Build%s.->")
	if header then
		info.level = tonumber(header:match('%slevel="(%d+)"'))
		info.class = header:match('%sclassName="([^"]*)"')
		info.ascendancy = header:match('%sascendClassName="([^"]*)"')
		info.mainSocketGroup = tonumber(header:match('%smainSocketGroup="(%d+)"'))
	end
	-- Active (non-support) skill gems, in order, de-duplicated
	local skills, seen = {}, {}
	for gemTag in text:gmatch("<Gem%s[^>]*>") do
		local name = gemTag:match('%snameSpec="([^"]*)"')
		local gemId = gemTag:match('%sgemId="([^"]*)"')
		local gemData = gemId and data.gems[gemId]
		local isSupport = gemData and gemData.grantedEffect and gemData.grantedEffect.support
		if name and name ~= "" and not isSupport and not seen[name] then
			seen[name] = true
			t_insert(skills, name)
		end
	end
	info.skills = skills
	-- Build notes are deliberately not returned: builds imported from the internet can carry text aimed at
	-- the AI reading tool results (prompt injection), and nothing here needs them.
	return info
end

local function scanBuilds(subPath, out, depth)
	local root = launch.main.buildPath
	local handle = NewFileSearch(root .. subPath .. "*.xml")
	while handle do
		local fileName = handle:GetFileName()
		local entry = {
			name = fileName:gsub("%.xml$", ""),
			folder = subPath ~= "" and subPath:gsub("/$", "") or nil,
			path = root .. subPath .. fileName,
			modified = handle:GetFileModifiedTime(),
		}
		t_insert(out, entry)
		if not handle:NextFile() then break end
	end
	if depth < 4 then
		handle = NewFileSearch(root .. subPath .. "*", true)
		while handle do
			local folderName = handle:GetFileName()
			if folderName ~= "." and folderName ~= ".." then
				scanBuilds(subPath .. folderName .. "/", out, depth + 1)
			end
			if not handle:NextFile() then break end
		end
	end
end

local function listBuilds()
	local list = {}
	scanBuilds("", list, 0)
	return list
end

-- build_list's per-file results, keyed by path: { modified = <file time>, info = <parseBuildFile result> }
local buildInfoCache = {}

-- Matches on build name, folder, class, ascendancy and skill names (case-insensitive substring, all words must match)
local function matchBuild(entry, info, query)
	local hay = table.concat({ entry.name, entry.folder or "", info.class or "", info.ascendancy or "", table.concat(info.skills or {}, " ") }, " "):lower()
	for word in query:lower():gmatch("%S+") do
		local stem = word:gsub("s$", "")
		if not hay:find(stem, 1, true) then return false end
	end
	return true
end

function api.build_list(args)
	local query = args.query and args.query:match("%S") and args.query or nil
	local limit = args.limit or 50
	local res = {}
	local cache = {}
	for _, entry in ipairs(listBuilds()) do
		-- Reading and scanning every file is most of the cost: reuse what was read while the file is unchanged
		local hit = buildInfoCache[entry.path]
		local info = hit and hit.modified == entry.modified and hit.info or parseBuildFile(entry.path) or {}
		cache[entry.path] = { modified = entry.modified, info = info }
		if not query or matchBuild(entry, info, query) then
			entry.class, entry.ascendancy, entry.level, entry.skills = info.class, info.ascendancy, info.level, info.skills
			t_insert(res, entry)
		end
	end
	buildInfoCache = cache -- only builds that still exist
	t_sort(res, function(a, b) return (a.modified or 0) > (b.modified or 0) end)
	while #res > limit do table.remove(res) end
	local current = currentBuild(true)
	return { buildPath = launch.main.buildPath, open = current and current.dbFileName or nil, builds = res }
end

-- Build notes (author-written free text). Only the host's build_notes tool calls this, and it asks the user
-- before passing the text on, because notes from imported builds can carry prompt injection.
local function unescapeXml(s)
	return (s:gsub("&lt;", "<"):gsub("&gt;", ">"):gsub("&quot;", '"'):gsub("&apos;", "'"):gsub("&amp;", "&"))
end

function api.build_notes(args)
	local res = {}
	if args.name then
		local wanted = tostring(args.name):lower()
		local found
		for _, entry in ipairs(listBuilds()) do
			local full = ((entry.folder and entry.folder .. "/" or "") .. entry.name):lower()
			if entry.name:lower() == wanted or full == wanted then found = entry break end
		end
		if not found then Fail("NOT_FOUND", "no saved build named '" .. tostring(args.name) .. "' (use build_list)") end
		local f = io.open(found.path, "r")
		local text = f and f:read("*a") or ""
		if f then f:close() end
		local notes = text:match("<Notes>(.-)</Notes>") or ""
		res.build, res.source, res.notes = found.name, "saved build file " .. found.path, unescapeXml(notes)
	else
		local build = currentBuild()
		local edit = build.notesTab and build.notesTab.controls and build.notesTab.controls.edit
		res.build = build.buildName
		res.source = build.importLink and ("imported from " .. build.importLink)
			or (build.dbFileName and ("saved build file " .. build.dbFileName)) or "unsaved build open in PoB"
		res.notes = edit and edit.buf or ""
	end
	res.notes = strip(res.notes)
	res.length = #res.notes
	return res
end

local function guardUnsaved(build, onUnsaved)
	if build and build.unsaved then
		if onUnsaved == "save" then
			if not build.dbFileName then
				Fail("UNSAVED_CHANGES", "The open build has never been saved; save it with build_save(saveAs=...) first, or pass onUnsaved='discard'.")
			end
			build:SaveDBFile()
		elseif onUnsaved ~= "discard" then
			Fail("UNSAVED_CHANGES", s_format("The open build '%s' has unsaved changes. Ask the user, then retry with onUnsaved='save' or 'discard'.", tostring(build.buildName)))
		end
	end
end

local function waitForBuild(predicate)
	return Defer(function()
		local main = launch.main
		if main.newMode or main.mode ~= "BUILD" then return false end
		local build = main.modes.BUILD
		if not predicate(build) or build.buildFlag then return false end
		return true, api.state()
	end)
end

function api.build_open(args)
	local path = args.path
	local builds = listBuilds()
	if not path then
		if not args.name then Fail("BAD_ARGS", "pass name or path") end
		local wanted = args.name:lower()
		local exact, partial = {}, {}
		for _, entry in ipairs(builds) do
			local n = entry.name:lower()
			if n == wanted or (entry.folder and (entry.folder .. "/" .. entry.name):lower() == wanted) then
				t_insert(exact, entry)
			elseif n:find(wanted, 1, true) then
				t_insert(partial, entry)
			end
		end
		local candidates = #exact > 0 and exact or partial
		if #candidates == 0 then Fail("NOT_FOUND", "no saved build matches '" .. args.name .. "' (use build_list to search)") end
		if #candidates > 1 then
			local names = {}
			for _, c in ipairs(candidates) do t_insert(names, (c.folder and c.folder .. "/" or "") .. c.name) end
			Fail("AMBIGUOUS", "several builds match: " .. table.concat(names, ", "))
		end
		path = candidates[1].path
	end
	-- Only builds that build_list finds: a prefix check alone would let "Builds/../../x" through, and a
	-- later build_save would then overwrite that file.
	local function norm(p) return tostring(p):gsub("\\", "/"):lower() end
	local known
	for _, entry in ipairs(builds) do
		if norm(entry.path) == norm(path) then known = entry.path break end
	end
	if not known then
		Fail("NOT_FOUND", "not a build in the PoB build folder (" .. launch.main.buildPath .. "); use build_list")
	end
	path = known
	local f = io.open(path, "r")
	if not f then Fail("NOT_FOUND", "cannot read " .. path) end
	f:close()
	guardUnsaved(currentBuild(true), args.onUnsaved)
	local name = path:match("([^/\\]+)%.xml$")
	launch.main:SetMode("BUILD", path, name)
	return waitForBuild(function(build) return build.dbFileName == path end)
end

function api.build_new(args)
	guardUnsaved(currentBuild(true), args.onUnsaved)
	launch.main:SetMode("BUILD", false, args.name or "Unnamed build")
	return waitForBuild(function(build) return not build.dbFileName end)
end

function api.build_save(args)
	local build = currentBuild()
	if args.saveAs then
		local name = safeBuildName(args.saveAs)
		build.dbFileName = launch.main.buildPath .. name .. ".xml"
		build.buildName = name
	elseif not build.dbFileName then
		Fail("BAD_ARGS", "this build has never been saved; pass saveAs=<name>")
	end
	build:SaveDBFile()
	return { saved = build.dbFileName, name = build.buildName }
end

function api.ui_focus(args)
	local build = currentBuild()
	local tab = (args.tab or ""):upper()
	if not VIEW_MODES[tab] then Fail("BAD_ARGS", "tab must be one of tree, skills, items, calcs, config, notes, party, import") end
	build.viewMode = tab
	return { view = tab }
end

---------------------------------------------------------------------------
-- Stats
---------------------------------------------------------------------------

local function sidebarRows(build)
	local rows = {}
	for _, row in ipairs(build.controls.statBox.list or {}) do
		if row[1] then
			local label = strip(row[1]):gsub(":$", "")
			t_insert(rows, row[2] and { label = label, value = strip(row[2]) } or { note = label })
		end
	end
	return rows
end

local function warnings(build)
	local res = {}
	for _, line in ipairs((build.controls.warnings and build.controls.warnings.lines) or {}) do
		t_insert(res, strip(line))
	end
	return res
end

local function skillGroups(build)
	local groups = {}
	for index, group in ipairs(build.skillsTab.socketGroupList) do
		local gems = {}
		for _, gem in ipairs(group.gemList) do
			local ge = gem.gemData and gem.gemData.grantedEffect
			t_insert(gems, {
				name = gem.nameSpec,
				level = gem.level,
				quality = gem.quality,
				enabled = gem.enabled,
				support = (ge and ge.support) or false,
			})
		end
		t_insert(groups, {
			index = index,
			label = strip(group.displayLabel or group.label),
			enabled = group.enabled,
			includeInFullDPS = group.includeInFullDPS or false,
			isMain = index == build.mainSocketGroup,
			gems = gems,
		})
	end
	return groups
end

local function setNames(order, sets, activeId)
	local res = {}
	for _, id in ipairs(order or {}) do
		local s = sets[id]
		t_insert(res, { id = id, title = s and (s.title or "Default") or "?", active = id == activeId })
	end
	return res
end

function api.build_summary()
	local build = currentBuild()
	local main = build.calcsTab.mainEnv and build.calcsTab.mainEnv.player and build.calcsTab.mainEnv.player.mainSkill
	local res = api.state().build
	res.mainSkill = main and strip(build.calcsTab.calcs.getActiveSkillDisplayName(main)) or nil
	res.sidebar = sidebarRows(build)
	res.warnings = warnings(build)
	res.headline = headline(build)
	res.skillGroups = skillGroups(build)
	local trees = {}
	for i, spec in ipairs(build.treeTab.specList or {}) do
		t_insert(trees, { id = i, title = spec.title or "Default", active = i == build.treeTab.activeSpec })
	end
	res.sets = {
		tree = trees,
		items = setNames(build.itemsTab.itemSetOrderList, build.itemsTab.itemSets, build.itemsTab.activeItemSetId),
		skills = setNames(build.skillsTab.skillSetOrderList, build.skillsTab.skillSets, build.skillsTab.activeSkillSetId),
		config = setNames(build.configTab.configSetOrderList, build.configTab.configSets, build.configTab.activeConfigSetId),
	}
	local pointsUsed, ascUsed = build.spec:CountAllocNodes()
	res.passivePoints = { used = pointsUsed, ascendancyUsed = ascUsed }
	return res
end

local function exportValue(v, depth)
	if isFinite(v) or type(v) == "string" or type(v) == "boolean" then return v end
	if type(v) == "table" and depth < 2 then
		local t = {}
		for k, sub in pairs(v) do
			if type(k) == "string" then
				local e = exportValue(sub, depth + 1)
				if e ~= nil then t[k] = e end
			end
		end
		return t
	end
	return nil
end

function api.stats_get(args)
	local build = currentBuild()
	local out = outputOf(build)
	if args.actor == "minion" then
		out = out.Minion or Fail("NO_MINION", "the main skill has no minion")
	end
	if not args.names or #args.names == 0 then
		return { sidebar = sidebarRows(build), headline = headline(build) }
	end
	local res, missing = {}, {}
	for _, name in ipairs(args.names) do
		local v = exportValue(out[name], 0)
		if v == nil then t_insert(missing, name) else res[name] = v end
	end
	return { values = res, missing = #missing > 0 and missing or nil }
end

function api.stats_search(args)
	local build = currentBuild()
	local out = outputOf(build)
	if args.actor == "minion" then out = out.Minion or {} end
	local pattern = (args.pattern or ""):lower()
	local keys = {}
	for k, v in pairs(out) do
		if type(k) == "string" and k:lower():find(pattern, 1, true) and (isFinite(v) or type(v) == "boolean") then
			t_insert(keys, k)
		end
	end
	t_sort(keys)
	local res = {}
	for i = 1, math.min(#keys, args.limit or 100) do res[keys[i]] = out[keys[i]] end
	return { count = #keys, values = res }
end

---------------------------------------------------------------------------
-- Passive tree
---------------------------------------------------------------------------

local function nodeInfo(spec, node)
	return {
		id = node.id,
		name = node.dn,
		type = node.type,
		allocated = spec.allocNodes[node.id] ~= nil,
		pathCost = (not spec.allocNodes[node.id]) and node.path and #node.path or nil,
		ascendancy = node.ascendancyName,
		stats = node.sd,
	}
end

local function findNodes(spec, query)
	local id = tonumber(query)
	if id then
		local node = spec.nodes[id]
		return node and { node } or {}, {}
	end
	local q = tostring(query):lower()
	local exact, partial = {}, {}
	for _, node in pairs(spec.nodes) do
		if node.dn and node.type ~= "ClassStart" and node.type ~= "AscendClassStart" then
			local dn = node.dn:lower()
			if dn == q then
				t_insert(exact, node)
			elseif dn:find(q, 1, true) then
				t_insert(partial, node)
			else
				for _, line in ipairs(node.sd or {}) do
					if line:lower():find(q, 1, true) then
						t_insert(partial, node)
						break
					end
				end
			end
		end
	end
	local function byCost(a, b)
		local ca, cb = a.path and #a.path or 1e9, b.path and #b.path or 1e9
		if ca ~= cb then return ca < cb end
		return a.id < b.id
	end
	t_sort(exact, byCost)
	t_sort(partial, byCost)
	return exact, partial
end

function api.tree_search(args)
	local spec = currentBuild().spec
	local exact, partial = findNodes(spec, args.query or "")
	local res = {}
	local limit = args.limit or 15
	for _, list in ipairs({ exact, partial }) do
		for _, node in ipairs(list) do
			if #res >= limit then break end
			if (not args.type or node.type == args.type) and (args.allocated == nil or (spec.allocNodes[node.id] ~= nil) == args.allocated) then
				t_insert(res, nodeInfo(spec, node))
			end
		end
	end
	return { count = #exact + #partial, nodes = res }
end

local function resolveNode(spec, ref)
	local exact, partial = findNodes(spec, ref)
	local candidates = #exact > 0 and exact or partial
	if #candidates == 0 then Fail("NOT_FOUND", "no passive node matches '" .. tostring(ref) .. "'") end
	if #exact == 0 and #partial > 1 then
		local names = {}
		for i = 1, math.min(8, #partial) do t_insert(names, s_format("%s (%d)", partial[i].dn, partial[i].id)) end
		Fail("AMBIGUOUS", "several nodes match '" .. tostring(ref) .. "': " .. table.concat(names, ", ") .. "; pass a node id")
	end
	return candidates[1]
end

function api.tree_get()
	local build = currentBuild()
	local spec = build.spec
	local keystones, notables, sockets, ascendancy = {}, {}, {}, {}
	local count = 0
	for id, node in pairs(spec.allocNodes) do
		count = count + 1
		if node.ascendancyName then
			if node.type ~= "AscendClassStart" then t_insert(ascendancy, node.dn) end
		elseif node.type == "Keystone" then t_insert(keystones, node.dn)
		elseif node.type == "Notable" then t_insert(notables, node.dn)
		elseif node.type == "Socket" then
			local slot = build.itemsTab.slots["Jewel " .. id]
			local jewel = slot and slot.selItemId ~= 0 and build.itemsTab.items[slot.selItemId]
			t_insert(sockets, { id = id, jewel = jewel and strip(jewel.title or jewel.name) or nil })
		end
	end
	t_sort(keystones); t_sort(notables); t_sort(ascendancy)
	local used, ascUsed = spec:CountAllocNodes()
	return {
		class = spec.curClassName, ascendancy = spec.curAscendClassName, treeVersion = spec.treeVersion,
		allocatedNodes = count, pointsUsed = used, ascendancyPointsUsed = ascUsed,
		keystones = keystones, notables = notables, ascendancyNodes = ascendancy, jewelSockets = sockets,
	}
end

function api.tree_path_to(args)
	local build = currentBuild()
	local spec = build.spec
	local node = resolveNode(spec, args.node)
	if spec.allocNodes[node.id] then
		return { alreadyAllocated = true, node = nodeInfo(spec, node) }
	end
	if not node.path then
		Fail("UNREACHABLE", s_format("%s (%d) cannot be reached from the current tree", tostring(node.dn), node.id))
	end
	local path = {}
	for i = #node.path, 1, -1 do
		local n = node.path[i]
		t_insert(path, { id = n.id, name = n.dn, type = n.type })
	end
	local before = headline(build)
	spec:AllocNode(node)
	spec:AddUndoState()
	reveal(build, args, "TREE")
	return afterRecalc(build, before, { node = nodeInfo(spec, node), pointsSpent = #path, path = path })
end

-- tree_allocate lives in Analysis.lua (shared-path allocation with optional preview)

function api.tree_deallocate(args)
	local build = currentBuild()
	local spec = build.spec
	local before = headline(build)
	local beforeCount = 0
	for _ in pairs(spec.allocNodes) do beforeCount = beforeCount + 1 end
	local removed = {}
	for _, ref in ipairs(capList(args.nodes or {}, 200, "nodes")) do
		local node = resolveNode(spec, ref)
		if spec.allocNodes[node.id] then
			spec:DeallocNode(node)
			t_insert(removed, { id = node.id, name = node.dn })
		end
	end
	local afterCount = 0
	for _ in pairs(spec.allocNodes) do afterCount = afterCount + 1 end
	if #removed > 0 then spec:AddUndoState() end
	reveal(build, args, "TREE")
	return afterRecalc(build, before, { deallocated = removed, totalNodesRemoved = beforeCount - afterCount })
end

---------------------------------------------------------------------------
-- Skills
---------------------------------------------------------------------------

function api.skills_list()
	local build = currentBuild()
	return { mainSocketGroup = build.mainSocketGroup, groups = skillGroups(build) }
end

-- gems: { {name=, level=, quality=}, ... }; the first gem is the active skill
function api.skill_group_add(args)
	local build = currentBuild()
	local lines = {}
	if args.label then t_insert(lines, "Label: " .. args.label) end
	for _, gem in ipairs(capList(args.gems or {}, 20, "gems")) do
		if type(gem) == "string" then gem = { name = gem } end
		if not gem.name or not gem.name:match("^[ %a':]+$") then
			Fail("BAD_ARGS", "gem names may only contain letters, spaces, ' and : (got " .. tostring(gem.name) .. ")")
		end
		t_insert(lines, s_format("%s %d/%d  1", gem.name,
			math.floor(clampNumber(gem.level or 1, 1, 40, "gem level")), math.floor(clampNumber(gem.quality or 0, 0, 50, "gem quality"))))
	end
	if #lines == 0 then Fail("BAD_ARGS", "pass at least one gem") end
	local before = headline(build)
	local countBefore = #build.skillsTab.socketGroupList
	-- PasteSocketGroup reads the clipboard first; make it use our text instead
	local origPaste = Paste
	Paste = function() return nil end
	local ok, err = pcall(build.skillsTab.PasteSocketGroup, build.skillsTab, table.concat(lines, "\n"))
	Paste = origPaste
	if not ok then error(err, 0) end
	local group = build.skillsTab.socketGroupList[#build.skillsTab.socketGroupList]
	if #build.skillsTab.socketGroupList == countBefore then Fail("BAD_ARGS", "PoB did not accept the skill group (unknown gem names?)") end
	local unknown = {}
	for _, gem in ipairs(group.gemList) do
		if not gem.gemData then t_insert(unknown, gem.nameSpec) end
	end
	if args.makeMain then build.mainSocketGroup = #build.skillsTab.socketGroupList end
	reveal(build, args, "SKILLS")
	return afterRecalc(build, before, { index = #build.skillsTab.socketGroupList, unknownGems = #unknown > 0 and unknown or nil })
end

-- The main skill's options as PoB's sidebar dropdowns show them
local function mainSkillInfo(build)
	local group = build.skillsTab.socketGroupList[build.mainSocketGroup]
	if not group then return nil end
	local list = group.displaySkillList or {}
	local idx = group.mainActiveSkill or 1
	local activeSkills = {}
	for i, s in ipairs(list) do
		t_insert(activeSkills, { index = i, name = strip(build.calcsTab.calcs.getActiveSkillDisplayName(s)), selected = i == idx })
	end
	local res = { group = build.mainSocketGroup, groupLabel = strip(group.displayLabel or group.label), activeSkills = activeSkills }
	local active = list[idx]
	local effect = active and active.activeEffect
	local ge = effect and effect.grantedEffect
	if ge then
		local src = effect.srcInstance or {}
		if ge.statSets and #ge.statSets > 1 then
			local sel = src.statSet and src.statSet[ge.id] or 1
			res.statSets = {}
			for i, s in ipairs(ge.statSets) do t_insert(res.statSets, { index = i, label = strip(s.label), selected = i == sel }) end
		end
		if ge.parts and #ge.parts > 1 then
			local sel = src.skillPart or 1
			res.parts = {}
			for i, p in ipairs(ge.parts) do t_insert(res.parts, { index = i, name = strip(p.name), selected = i == sel }) end
		end
	end
	return res
end

-- Pick an option by index or (case-insensitive substring of) its name
local function pickOption(options, ref, field, what)
	if type(ref) == "string" and ref:match("^%s*%d+%s*$") then ref = tonumber(ref) end
	if type(ref) == "number" then
		if options[ref] then return ref end
		Fail("BAD_ARGS", s_format("%s index %d does not exist", what, ref))
	end
	local q = tostring(ref):lower()
	local found
	for i, o in ipairs(options) do
		local name = (o[field] or ""):lower()
		if name == q then return i end
		if not found and name:find(q, 1, true) then found = i end
	end
	if found then return found end
	local names = {}
	for _, o in ipairs(options) do t_insert(names, o[field]) end
	Fail("BAD_ARGS", s_format("no %s matches '%s' (options: %s)", what, tostring(ref), table.concat(names, ", ")))
end

-- Resolve a skill group by index or by the name of an active (non-support) skill in it
local function resolveGroup(build, ref)
	local groups = build.skillsTab.socketGroupList
	if type(ref) == "string" and ref:match("^%s*%d+%s*$") then ref = tonumber(ref) end
	if type(ref) == "number" then
		return groups[ref] and ref or Fail("BAD_ARGS", "no skill group " .. ref)
	end
	local q = tostring(ref):lower()
	local exact, partial = {}, {}
	for i, group in ipairs(groups) do
		for _, gem in ipairs(group.gemList) do
			local ge = gem.gemData and gem.gemData.grantedEffect
			local name = gem.nameSpec and gem.nameSpec:lower()
			if name and not (ge and ge.support) then
				if name == q then t_insert(exact, i) break end
				if name:find(q, 1, true) then t_insert(partial, i) break end
			end
		end
	end
	local matches = #exact > 0 and exact or partial
	if #matches == 0 then Fail("NOT_FOUND", "no skill group has a skill matching '" .. tostring(ref) .. "' (see skills_list)") end
	if #matches > 1 then
		local labels = {}
		for _, i in ipairs(matches) do t_insert(labels, s_format("%d: %s", i, strip(groups[i].displayLabel or groups[i].label))) end
		Fail("AMBIGUOUS", "several skill groups match '" .. tostring(ref) .. "' (" .. table.concat(labels, "; ") .. "); use the group index")
	end
	return matches[1]
end

-- Edit skill groups like the Skills tab's group controls: enabled, include in Full DPS, label
function api.skill_group_edit(args)
	local build = currentBuild()
	local skillsTab = build.skillsTab
	local refs = args.groups or (args.group and { args.group }) or Fail("BAD_ARGS", "pass groups: skill names or group indexes")
	if args.enabled == nil and args.includeInFullDPS == nil and args.label == nil then
		Fail("BAD_ARGS", "nothing to change: pass enabled, includeInFullDPS and/or label")
	end
	local indexes = {}
	for _, ref in ipairs(refs) do t_insert(indexes, resolveGroup(build, ref)) end
	local before = headline(build)
	local edited = {}
	for _, i in ipairs(indexes) do
		local group = skillsTab.socketGroupList[i]
		if args.enabled ~= nil then group.enabled = args.enabled end
		if args.includeInFullDPS ~= nil then group.includeInFullDPS = args.includeInFullDPS end
		if args.label ~= nil then
			group.label = args.label
			skillsTab:ProcessSocketGroup(group)
		end
		t_insert(edited, { index = i, label = strip(group.displayLabel or group.label), enabled = group.enabled,
			includeInFullDPS = group.includeInFullDPS or false })
	end
	-- Keep the Skills tab's checkboxes in step if it is showing one of these groups
	local shown = skillsTab.displayGroup
	if shown and skillsTab.controls.groupEnabled then
		skillsTab.controls.groupEnabled.state = shown.enabled
		skillsTab.controls.includeInFullDPS.state = shown.includeInFullDPS and shown.enabled
	end
	skillsTab:AddUndoState()
	skillsTab.modFlag = true
	reveal(build, args, nil)
	local deferred = afterRecalc(build, before, { edited = edited })
	local inner = deferred.fn
	deferred.fn = function()
		local done, res = inner()
		if done then
			-- Full DPS breakdown per skill, as in the sidebar
			local out = outputOf(build)
			if type(out.SkillDPS) == "table" then
				res.fullDPSSkills = {}
				for _, s in ipairs(out.SkillDPS) do
					t_insert(res.fullDPSSkills, { name = strip(s.name), dps = s.dps, count = s.count, skillPart = s.skillPart and strip(s.skillPart) or nil })
				end
			end
			res.fullDPS = out.FullDPS
		end
		return done, res
	end
	return deferred
end

-- Set the main skill like the sidebar dropdowns: group, active skill within it, stat set, skill part, stages
function api.main_skill_set(args)
	local build = currentBuild()
	local groups = build.skillsTab.socketGroupList
	local groupIndex = args.group
	if not groupIndex and args.skill then
		local q = args.skill:lower()
		local matches = {}
		for i, group in ipairs(groups) do
			for _, gem in ipairs(group.gemList) do
				local ge = gem.gemData and gem.gemData.grantedEffect
				if not (ge and ge.support) and gem.nameSpec and gem.nameSpec:lower():find(q, 1, true) then
					t_insert(matches, i)
					break
				end
			end
		end
		if #matches == 0 then Fail("NOT_FOUND", "no skill group has a skill matching '" .. args.skill .. "' (see skills_list)") end
		if #matches > 1 then
			local labels = {}
			for _, i in ipairs(matches) do t_insert(labels, s_format("%d: %s", i, strip(groups[i].displayLabel or groups[i].label))) end
			Fail("AMBIGUOUS", "several skill groups match '" .. args.skill .. "' (" .. table.concat(labels, "; ") .. "); pass group=<index>")
		end
		groupIndex = matches[1]
	end
	if groupIndex then
		if not groups[groupIndex] then Fail("BAD_ARGS", "no skill group " .. tostring(groupIndex)) end
		build.mainSocketGroup = groupIndex
	end
	local group = groups[build.mainSocketGroup]
	if not group then Fail("NO_SKILLS", "the build has no skill groups") end
	local list = group.displaySkillList or {}
	-- Within the group, pick the active skill: explicit, else the one matching the skill name
	local activeRef = args.activeSkill
	if not activeRef and args.skill and #list > 1 then activeRef = args.skill end
	if activeRef then
		local options = {}
		for i, s in ipairs(list) do options[i] = { name = build.calcsTab.calcs.getActiveSkillDisplayName(s) } end
		group.mainActiveSkill = pickOption(options, activeRef, "name", "active skill")
	end
	local active = list[group.mainActiveSkill or 1]
	local effect = active and active.activeEffect
	local ge = effect and effect.grantedEffect
	if args.statSet then
		if not (ge and ge.statSets and #ge.statSets > 1) then Fail("BAD_ARGS", "this skill has only one stat set") end
		local options = {}
		for i, s in ipairs(ge.statSets) do options[i] = { label = strip(s.label) } end
		local src = effect.srcInstance
		src.statSet = src.statSet or {}
		src.statSet[ge.id] = pickOption(options, args.statSet, "label", "stat set")
	end
	if args.part then
		if not (ge and ge.parts and #ge.parts > 1) then Fail("BAD_ARGS", "this skill has no skill parts") end
		local options = {}
		for i, p in ipairs(ge.parts) do options[i] = { name = strip(p.name) } end
		effect.srcInstance.skillPart = pickOption(options, args.part, "name", "skill part")
	end
	if args.stages then
		effect.srcInstance.skillStageCount = math.floor(clampNumber(args.stages, 1, 1000, "stages"))
	end
	local before = headline(build)
	build.modFlag = true
	reveal(build, args, nil)
	local deferred = afterRecalc(build, before, {})
	-- Report the resulting selection (and the options the main skill now offers) once recalculated
	local inner = deferred.fn
	deferred.fn = function()
		local done, res = inner()
		if done then res.mainSkill = mainSkillInfo(build) end
		return done, res
	end
	return deferred
end

---------------------------------------------------------------------------
-- Character
---------------------------------------------------------------------------

function api.build_set(args)
	local build = currentBuild()
	local spec = build.spec
	local before = headline(build)
	local changed = {}
	if args.class then
		local wanted = args.class:lower()
		local classId
		for id, class in pairs(spec.tree.classes) do
			if class.name:lower() == wanted then classId = id end
		end
		if not classId then Fail("BAD_ARGS", "unknown class " .. args.class) end
		if classId ~= spec.curClassId then
			if spec:CountAllocNodes() > 0 and not spec:IsClassConnected(classId) and not args.resetTree then
				Fail("TREE_RESET_REQUIRED", "changing class would reset the passive tree; ask the user, then retry with resetTree=true")
			end
			spec:SelectClass(classId)
			changed.class = spec.curClassName
		end
	end
	if args.ascendancy then
		local wanted = args.ascendancy:lower()
		local found
		for i = 0, #spec.curClass.classes do
			local asc = spec.curClass.classes[i]
			if asc and asc.name:lower() == wanted then found = i end
		end
		if not found then Fail("BAD_ARGS", "unknown ascendancy " .. args.ascendancy .. " for " .. tostring(spec.curClassName)) end
		spec:SelectAscendClass(found)
		changed.ascendancy = spec.curAscendClassName
	end
	if args.level then
		build.characterLevel = math.floor(clampNumber(args.level, 1, 100, "level"))
		build.characterLevelAutoMode = false
		build.controls.characterLevel:SetText(build.characterLevel)
		build.controls.levelScalingButton.label = "Manual"
		changed.level = build.characterLevel
	end
	if args.levelAuto ~= nil then
		build.characterLevelAutoMode = args.levelAuto
		build.controls.levelScalingButton.label = args.levelAuto and "Auto" or "Manual"
		changed.levelAuto = args.levelAuto
	end
	if args.name then
		build.buildName = args.name
		changed.name = args.name
	end
	spec:AddUndoState()
	spec:SetWindowTitleWithBuildClass()
	build.configTab:BuildModList()
	build.modFlag = true
	return afterRecalc(build, before, { set = changed })
end

---------------------------------------------------------------------------
-- Items
---------------------------------------------------------------------------

local function gearSlots(itemsTab)
	local res = {}
	for _, slot in ipairs(itemsTab.orderedSlots) do
		if not slot.nodeId and not slot.inactive then t_insert(res, slot) end
	end
	return res
end

function api.items_equipped(args)
	local build = currentBuild()
	local itemsTab = build.itemsTab
	local res = {}
	for _, slot in ipairs(itemsTab.orderedSlots) do
		if not slot.inactive and slot.selItemId and slot.selItemId ~= 0 then
			local item = itemsTab.items[slot.selItemId]
			if item then
				local s = itemSummary(item, args.full)
				s.slot = slot.slotName
				t_insert(res, s)
			end
		end
	end
	return { itemSet = itemsTab.activeItemSet and itemsTab.activeItemSet.title or "Default", items = res }
end

-- Split pasted text into individual item texts.
-- In-game copies (Ctrl+C) start with "Item Class:"; PoB's own text starts with "Rarity:".
local function splitItems(text)
	text = text:gsub("\r\n", "\n")
	local marker = text:find("Item Class:", 1, true) and "Item Class:" or "Rarity:"
	local chunks, current = {}, nil
	for line in (text .. "\n"):gmatch("([^\n]*)\n") do
		if line:find("^%s*" .. marker) then
			if current then t_insert(chunks, table.concat(current, "\n")) end
			current = { line }
		elseif current then
			t_insert(current, line)
		end
	end
	if current then t_insert(chunks, table.concat(current, "\n")) end
	if #chunks == 0 and text:match("%S") then chunks = { text } end
	return chunks
end

local function parseItems(text)
	local items, errors = {}, {}
	for index, raw in ipairs(splitItems(text or "")) do
		local ok, item = pcall(construct, "Item", raw)
		if ok and item and item.base then
			t_insert(items, item)
		else
			local firstLines = raw:gsub("\n", " | "):sub(1, 120)
			t_insert(errors, { index = index, error = ok and "unrecognised item base" or tostring(item), text = firstLines })
		end
	end
	return items, errors
end

-- Pick a slot for each item: rings fill Ring 1, Ring 2, Ring 3; a second weapon or an off-hand goes to Weapon 2; and so on.
local function assignSlots(itemsTab, items, overrides)
	local taken, res, unassigned = {}, {}, {}
	for index, item in ipairs(items) do
		local wanted = overrides and overrides[tostring(index)]
		local chosen
		if wanted then
			if itemsTab.slots[wanted] and itemsTab:IsItemValidForSlot(item, wanted) then chosen = wanted end
		else
			local primary = item:GetPrimarySlot()
			local base = primary:gsub(" %d+$", "")
			local candidates = { primary }
			for n = 1, 6 do t_insert(candidates, base .. " " .. n) end
			if primary == "Weapon 1" then t_insert(candidates, "Weapon 2") end
			for _, slotName in ipairs(candidates) do
				if not taken[slotName] and itemsTab.slots[slotName] and not itemsTab.slots[slotName].nodeId
					and itemsTab:IsItemValidForSlot(item, slotName) then
					chosen = slotName
					break
				end
			end
		end
		if chosen then
			taken[chosen] = true
			t_insert(res, { item = item, slot = chosen })
		else
			t_insert(unassigned, { item = item, reason = wanted and ("not valid for slot " .. wanted) or "no free matching slot (jewels are not placed automatically)" })
		end
	end
	return res, unassigned
end

function api.item_parse(args)
	local build = currentBuild()
	local items, errors = parseItems(args.text)
	local assigned, unassigned = assignSlots(build.itemsTab, items)
	local res = {}
	local unsupportedCount = 0
	for _, item in ipairs(items) do
		local lines = unsupportedLines(item)
		if lines then unsupportedCount = unsupportedCount + #lines end
	end
	for _, a in ipairs(assigned) do
		local s = itemSummary(a.item)
		s.slot = a.slot
		t_insert(res, s)
	end
	for _, u in ipairs(unassigned) do
		local s = itemSummary(u.item)
		s.slot = nil
		s.slotProblem = u.reason
		t_insert(res, s)
	end
	return { items = res, errors = errors, unsupportedLineCount = unsupportedCount > 0 and unsupportedCount or nil }
end

-- Add pasted item(s) to the build and equip them (in the active item set) unless equip=false
function api.item_add(args)
	local build = currentBuild()
	local itemsTab = build.itemsTab
	local items, errors = parseItems(args.text)
	if #items == 0 then Fail("BAD_ARGS", "no items could be parsed from the text") end
	local before = headline(build)
	local assigned, unassigned = {}, {}
	if args.equip ~= false then
		assigned, unassigned = assignSlots(itemsTab, items, args.slots)
	else
		for _, item in ipairs(items) do t_insert(unassigned, { item = item, reason = "equip=false" }) end
	end
	local added = {}
	for _, a in ipairs(assigned) do
		itemsTab:AddItem(a.item, true)
		itemsTab.slots[a.slot]:SetSelItemId(a.item.id)
		local s = itemSummary(a.item)
		s.slot = a.slot
		t_insert(added, s)
	end
	for _, u in ipairs(unassigned) do
		itemsTab:AddItem(u.item, true)
		local s = itemSummary(u.item)
		s.notEquipped = u.reason
		t_insert(added, s)
	end
	itemsTab:PopulateSlots()
	itemsTab:AddUndoState()
	itemsTab.modFlag = true
	reveal(build, args, "ITEMS")
	return afterRecalc(build, before, { items = added, parseErrors = errors })
end

---------------------------------------------------------------------------
-- Config
---------------------------------------------------------------------------

local configOptions
local function getConfigOptions()
	if not configOptions then
		configOptions = LoadModule("Modules/ConfigOptions")
	end
	return configOptions
end

local function configIndex()
	local index, section = {}, nil
	for _, opt in ipairs(getConfigOptions()) do
		if opt.section then
			section = opt.section
		elseif opt.var then
			opt._section = section
			index[opt.var] = opt
		end
	end
	return index
end

local function configDefault(configTab, opt)
	local ok, v = pcall(configTab.GetDefaultState, configTab, opt.var)
	if ok and v ~= nil then return v end
	if opt.type == "check" then return false end
	if opt.type == "list" and opt.list then return opt.list[opt.defaultIndex or 1].val end
	return opt.defaultState
end

function api.config_list(args)
	local build = currentBuild()
	configIndex() -- tags each option with its section (needed for the section filter)
	local configTab = build.configTab
	local input = configTab.input
	local query = args.query and args.query:lower()
	local res = {}
	for _, opt in ipairs(getConfigOptions()) do
		if opt.var and opt.type then
			local control = configTab.varControls[opt.var]
			local visible = control and control:IsShown() or false
			local value = input[opt.var]
			local default = configDefault(configTab, opt)
			local changed = value ~= nil and value ~= default
			local label = strip(opt.label or opt.var):gsub(":$", "")
			local matches = not query or label:lower():find(query, 1, true) or opt.var:lower():find(query, 1, true)
			if matches and (not args.visibleOnly or visible or changed) and (not args.changedOnly or changed)
				and (not args.section or (opt._section or ""):lower() == args.section:lower()) then
				local entry = { var = opt.var, label = label, type = opt.type, value = value, default = default, visible = visible }
				if opt.type == "list" then
					entry.options = {}
					for _, o in ipairs(opt.list or {}) do t_insert(entry.options, { value = o.val, label = strip(o.label) }) end
				end
				t_insert(res, entry)
			end
		end
	end
	local limit = args.limit or 80
	local total = #res
	while #res > limit do table.remove(res) end
	return { total = total, options = res }
end

local function coerceConfig(opt, value)
	local t = opt.type
	if t == "check" then
		if type(value) ~= "boolean" then Fail("BAD_ARGS", opt.var .. " expects true/false") end
	elseif t == "count" or t == "integer" or t == "float" or t == "countAllowZero" then
		value = clampNumber(value, -1e9, 1e9, opt.var)
		if t ~= "float" then value = math.floor(value + 0.5) end
	elseif t == "list" then
		local found
		for _, o in ipairs(opt.list or {}) do
			if o.val == value or tostring(o.val) == tostring(value) then found = o.val end
		end
		if found == nil then Fail("BAD_ARGS", opt.var .. " must be one of its listed option values (see config_list)") end
		value = found
	elseif t == "text" then
		value = tostring(value)
	end
	return value
end

local function applyConfigValues(build, values)
	local index = configIndex()
	local configTab = build.configTab
	local applied = {}
	for var, value in pairs(values) do
		if var == "customMods" then
			configTab.input.customMods = tostring(value)
			applied[var] = value
		else
			local opt = index[var] or Fail("BAD_ARGS", "unknown config option: " .. tostring(var))
			configTab.input[var] = coerceConfig(opt, value)
			applied[var] = configTab.input[var]
		end
	end
	configTab:UpdateControls()
	configTab:BuildModList()
	configTab.modFlag = true
	return applied
end

function api.config_set(args)
	local build = currentBuild()
	if type(args.values) ~= "table" then Fail("BAD_ARGS", "values must be an object of {var: value}") end
	local before = headline(build)
	local applied = applyConfigValues(build, args.values)
	reveal(build, args, "CONFIG")
	return afterRecalc(build, before, { applied = applied })
end

---------------------------------------------------------------------------
-- Gear comparison
---------------------------------------------------------------------------

-- Campaign assumptions: act -> resistance penalty and completed quest rewards
local function actAssumptions(act)
	local values = {}
	local penaltyOpt = configIndex().resistancePenalty
	if penaltyOpt and penaltyOpt.list then
		local idx = math.max(1, math.min(act, #penaltyOpt.list))
		values.resistancePenalty = penaltyOpt.list[idx].val
	end
	for _, quest in ipairs(data.questRewards or {}) do
		if quest.useConfig ~= false and quest.Act then
			local key = "quest" .. quest.Description .. quest.Area .. quest.Info
			if quest.Stat then
				values[key] = quest.Act < act
			end
		end
	end
	return values
end

local GAP_STATS = {
	"Life", "EnergyShield", "Mana", "Spirit", "TotalEHP", "Armour", "Evasion",
	"FireResist", "ColdResist", "LightningResist", "ChaosResist",
	"Str", "Dex", "Int", "ReqStr", "ReqDex", "ReqInt",
	"FullDPS", "CombinedDPS", "TotalDPS", "MovementSpeedMod",
}

local function snapshotStats(build)
	local out = outputOf(build)
	local res = {}
	for _, k in ipairs(GAP_STATS) do
		if isFinite(out[k]) then res[k] = out[k] end
	end
	for _, k in ipairs({ "FireResist", "ColdResist", "LightningResist", "ChaosResist" }) do
		if isFinite(out[k .. "Total"]) then res[k .. "Uncapped"] = out[k .. "Total"] end
	end
	for _, attr in ipairs({ "Str", "Dex", "Int" }) do
		local src = out["Req" .. attr .. "Item"]
		if type(src) == "table" then
			src = src.title or src.name or src.nameSpec or src.label or src.source
		end
		if type(src) == "string" then res["Req" .. attr .. "Source"] = strip(src) end
	end
	res.warnings = {}
	return res
end

function api.gear_compare(args)
	local build = currentBuild()
	local itemsTab, configTab = build.itemsTab, build.configTab
	local items, parseErrors = parseItems(args.text)
	if #items == 0 then Fail("BAD_ARGS", "no items could be parsed from the pasted text") end
	local assigned, unassigned = assignSlots(itemsTab, items, args.slots)

	-- Remember everything we touch
	local origSetId = itemsTab.activeItemSetId
	local origInput = copyTable(configTab.input)
	local origLevel, origLevelAuto = build.characterLevel, build.characterLevelAutoMode
	local origFlags = { items = itemsTab.modFlag, config = configTab.modFlag, build = build.modFlag }

	local assumptions = {}
	if args.act then
		for k, v in pairs(actAssumptions(args.act)) do assumptions[k] = v end
	end
	for k, v in pairs(args.config or {}) do assumptions[k] = v end

	local ok, result = pcall(function()
		if next(assumptions) then applyConfigValues(build, assumptions) end
		if args.level then
			build.characterLevel = math.floor(clampNumber(args.level, 1, 100, "level"))
			build.characterLevelAutoMode = false
		end
		recalcMainOnly(build)
		local planned = snapshotStats(build)

		-- Scratch item set with the pasted gear
		local newSet = itemsTab:NewItemSet(nil, args.setName or "Current gear (Claude)")
		local added = {}
		for _, a in ipairs(assigned) do
			itemsTab:AddItem(a.item, true)
			newSet[a.slot] = { selItemId = a.item.id }
			t_insert(added, a.item)
		end
		itemsTab:SetActiveItemSet(newSet.id, true)
		recalcMainOnly(build)
		local current = snapshotStats(build)

		-- Per-slot comparison: current (pasted) vs planned (original set)
		local origSet = itemsTab.itemSets[origSetId]
		local level = build.characterLevel
		local slots = {}
		local pastedBySlot = {}
		for _, a in ipairs(assigned) do pastedBySlot[a.slot] = a.item end
		for _, slot in ipairs(gearSlots(itemsTab)) do
			local name = slot.slotName
			local plannedId = origSet and origSet[name] and origSet[name].selItemId
			local plannedItem = plannedId and plannedId ~= 0 and itemsTab.items[plannedId] or nil
			local currentItem = pastedBySlot[name]
			if plannedItem or currentItem then
				local entry = { slot = name, current = itemSummary(currentItem), planned = itemSummary(plannedItem) }
				if plannedItem and plannedItem.requirements.level and plannedItem.requirements.level > level then
					entry.plannedLevelReqNotMet = true
				end
				t_insert(slots, entry)
			end
		end

		return { planned = planned, current = current, slots = slots, newSet = newSet, added = added }
	end)

	-- Restore: original set active, config and level as before
	itemsTab:SetActiveItemSet(origSetId, true)
	local keepSet = ok and args.persist
	if ok and not keepSet then
		for _, item in ipairs(result.added) do itemsTab:DeleteItem(item, true) end
		for i, id in ipairs(itemsTab.itemSetOrderList) do
			if id == result.newSet.id then itemsTab:DeleteItemSet(id, i) break end
		end
	end
	for k in pairs(configTab.input) do configTab.input[k] = nil end
	for k, v in pairs(origInput) do configTab.input[k] = v end
	build.characterLevel, build.characterLevelAutoMode = origLevel, origLevelAuto
	build.controls.characterLevel:SetText(build.characterLevel)
	configTab:UpdateControls()
	configTab:BuildModList()
	itemsTab:PopulateSlots()
	if keepSet then
		itemsTab:AddUndoState()
		build.viewMode = (args.reveal ~= false) and "ITEMS" or build.viewMode
	else
		itemsTab.modFlag, configTab.modFlag, build.modFlag = origFlags.items, origFlags.config, origFlags.build
	end
	build.buildFlag = true

	if not ok then error(result, 0) end

	local gaps = {}
	for k, p in pairs(result.planned) do
		local c = result.current[k]
		if type(p) == "number" and type(c) == "number" and p ~= c then gaps[k] = { current = c, planned = p, difference = c - p } end
	end
	local unassignedOut = {}
	for _, u in ipairs(unassigned) do
		local s = itemSummary(u.item)
		s.slotProblem = u.reason
		t_insert(unassignedOut, s)
	end
	-- Pasted lines PoB couldn't read: they are NOT in the "current gear" numbers
	local unsupported = {}
	for _, a in ipairs(assigned) do
		local lines = unsupportedLines(a.item)
		if lines then t_insert(unsupported, { slot = a.slot, item = strip(a.item.title or a.item.name), lines = lines }) end
	end
	return {
		unsupportedLines = #unsupported > 0 and unsupported or nil,
		unsupportedNote = #unsupported > 0 and "PoB could not read these pasted lines, so the current-gear stats leave them out." or nil,
		assumptions = { act = args.act, level = args.level or origLevel, config = assumptions },
		statsCurrentGear = result.current,
		statsPlannedGear = result.planned,
		statDifferences = gaps,
		slots = result.slots,
		unassignedItems = unassignedOut,
		parseErrors = parseErrors,
		keptItemSet = keepSet and (args.setName or "Current gear (Claude)") or nil,
	}
end

-- Path of Exile account login and character import
local accountModule = assert(loadfile(bridge.scriptDir .. "/PoBMCP/Account.lua"))()
accountModule(api, {
	Defer = Defer, Fail = Fail, log = log, bridge = bridge,
	strip = strip, currentBuild = currentBuild, headline = headline, diff = diff, construct = construct,
})

-- Path of Exile 2 Build Planner (.build) export
local gameExportModule = assert(loadfile(bridge.scriptDir .. "/PoBMCP/GameExport.lua"))()
gameExportModule(api, { Fail = Fail, bridge = bridge, currentBuild = currentBuild, strip = strip })

-- Simulate, affix rank, anoint rank, build issues, ailment stats, tree_allocate, snapshots, edit batch, import/export
local analysisModule = assert(loadfile(bridge.scriptDir .. "/PoBMCP/Analysis.lua"))()
analysisModule(api, {
	Defer = Defer, Fail = Fail, log = log, bridge = bridge,
	strip = strip, isFinite = isFinite, currentBuild = currentBuild, outputOf = outputOf,
	headline = headline, headlineOf = headlineOf, diff = diff, afterRecalc = afterRecalc, recalcNow = recalcNow,
	recalcMainOnly = recalcMainOnly, construct = construct,
	reveal = reveal, itemSummary = itemSummary, unsupportedLines = unsupportedLines,
	parseItems = parseItems, assignSlots = assignSlots, applyConfigValues = applyConfigValues,
	actAssumptions = actAssumptions, findNodes = findNodes, resolveNode = resolveNode, nodeInfo = nodeInfo,
	guardUnsaved = guardUnsaved, waitForBuild = waitForBuild, warnings = warnings,
	clampNumber = clampNumber, capList = capList,
})

-- Test-only commands: loaded only with POB_MCP_DEBUG=1 and when tests copied TestHooks.lua in
if bridge.debug then
	local hooks = loadfile(bridge.scriptDir .. "/PoBMCP/TestHooks.lua")
	if hooks then hooks()(api, { Fail = Fail, log = log }) end
end

return api

end
