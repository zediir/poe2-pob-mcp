-- pob-mcp: Path of Exile account login and character import.
--
-- Login reuses PoB's own pieces: LaunchServer.lua (the localhost OAuth redirect listener) and the same
-- PKCE + token exchange as Classes/PoEAPI.lua, then stores tokens through main.api:UpdateMain() exactly
-- like the Import tab does. Two differences, so the link can go through Claude:
--   * the authorization link is captured and returned instead of only being opened in a browser;
--   * the listener waits longer than PoB's built-in 30 s (patched in memory; LaunchServer.lua is untouched).
-- Character list/import drive the Import tab itself (ImportTab:DownloadCharacterList / DownloadCharacter /
-- ImportPassiveTreeAndJewels / ImportItemsAndSkills), so PoB's own parsing and error handling apply.

return function(api, h)

local Defer, Fail, log, bridge = h.Defer, h.Fail, h.log, h.bridge
local strip, currentBuild, headline, diff = h.strip, h.currentBuild, h.headline, h.diff
local construct = h.construct
local t_insert, s_format = table.insert, string.format

local dkjson = require("dkjson")
local base64 = require("base64")
local sha = require("sha2")

-- Same scopes as PoB's PoEAPI.lua (local there, so repeated here)
local SCOPES = { "account:profile", "account:leagues", "account:characters", "account:trade" }

-- Login state survives Api reloads
bridge.auth = bridge.auth or {}
local auth = bridge.auth

local function poeApi()
	local main = launch.main
	if not main.api then
		main.api = construct("PoEAPI", main.lastToken, main.lastRefreshToken, main.tokenExpiry)
	end
	return main.api
end

local function isAuthorized()
	local a = poeApi()
	return a.authToken ~= nil and a.refreshToken ~= nil
end

local function b64url(s)
	return (base64.encode(s):gsub("+", "-"):gsub("/", "_"):gsub("=+$", ""))
end

local function randomHex(n)
	local t = {}
	for i = 1, n do t[i] = s_format("%x", math.random(0, 15)) end
	return table.concat(t)
end

-- Keep the Import tab's status line in step with what we did
local function syncImportTab(mode, status)
	local build = currentBuild(true)
	if build and build.importTab then
		build.importTab.charImportMode = mode
		build.importTab.charImportStatus = status
	end
end

-- Called (async sub-call) by the patched LaunchServer.lua with the final authorization URL
function PoBMCP_AuthUrl(url)
	if auth.state == "starting" or auth.state == "pending" then
		auth.url = url
		auth.state = "pending"
		if auth.openBrowser then OpenURL(url) end
	end
end

local function finishLogin(code, errMsg, state, port, expectedState, verifier)
	if not code then
		auth.state, auth.error = "failed", tostring(errMsg or "login was cancelled, denied on pathofexile.com, or timed out")
		log("PoE login failed: %s", auth.error)
		return
	end
	if state ~= expectedState then
		auth.state, auth.error = "failed", "OAuth state mismatch"
		return
	end
	auth.state = "exchanging"
	local form = "client_id=pob&grant_type=authorization_code&code=" .. code
		.. "&redirect_uri=http://localhost:" .. port
		.. "&scope=" .. table.concat(SCOPES, " ")
		.. "&code_verifier=" .. verifier
	launch:DownloadPage("https://www.pathofexile.com/oauth/token", function(response, err)
		local body = response and response.body
		local data = (not err) and body and dkjson.decode(body)
		if err or type(data) ~= "table" or not data.access_token then
			auth.state, auth.error = "failed", "token exchange failed: " .. tostring(err or body)
			log("PoE token exchange failed: %s", auth.error)
			return
		end
		local a = poeApi()
		a.authToken = data.access_token
		a.refreshToken = data.refresh_token
		a.tokenExpiry = os.time() + (data.expires_in or 0)
		a.retries = 0
		a:UpdateMain() -- saves tokens in PoB's Settings.xml, as the Import tab does
		auth.state, auth.error, auth.url = "authorized", nil, nil
		syncImportTab("GETACCOUNTNAME", "Authenticated")
		log("PoE login succeeded")
	end, { body = form })
end

function api.account_status()
	local a = poeApi()
	local res = {
		authorized = isAuthorized(),
		tokenExpiresInSeconds = a.tokenExpiry and a.tokenExpiry > 0 and (a.tokenExpiry - os.time()) or nil,
		login = auth.state and { state = auth.state,
			expiresInSeconds = auth.state == "pending" and auth.expiresAt and math.max(0, auth.expiresAt - os.time()) or nil,
			error = auth.error } or nil,
	}
	if res.authorized and res.tokenExpiresInSeconds and res.tokenExpiresInSeconds < 0 then
		res.note = "access token expired; it is refreshed automatically on the next request"
	end
	return res
end

function api.account_authorize(args)
	if isAuthorized() and not args.force then
		return { alreadyAuthorized = true }
	end
	if auth.state == "pending" and auth.url and auth.expiresAt and os.time() < auth.expiresAt then
		-- A login is already waiting: hand out its link instead of starting a second listener
		if args.openBrowser ~= false and not args.returnUrl then OpenURL(auth.url) end
		return {
			loginAlreadyPending = true,
			browserOpened = args.openBrowser ~= false and not args.returnUrl,
			authUrl = args.returnUrl and auth.url or nil,
			expiresInSeconds = auth.expiresAt - os.time(),
		}
	end
	local timeout = math.max(60, math.min(900, args.timeoutSeconds or 300))
	local f = io.open(bridge.scriptDir .. "/LaunchServer.lua", "r")
	if not f then Fail("UNSUPPORTED", "LaunchServer.lua not found; this PoB version has no OAuth login") end
	local script = f:read("*a")
	f:close()
	-- Longer redirect wait, and hand the URL to us instead of only opening a browser
	local patched, n = script:gsub("(stopAt%s*=%s*os%.time%(%)%s*%+%s*)%d+", "%1" .. timeout)
	if n == 0 then
		log("LaunchServer.lua: timeout pattern not found; using PoB's default")
		timeout = 30
	end
	patched = patched:gsub("OpenURL%(url%)", "PoBMCP_AuthUrl(url)"):gsub("Copy%(url%)", "")

	-- PKCE verifier and state must be unguessable. Lua has no secure RNG and math.random seeded from the clock
	-- is predictable, so hash the bridge's secret token (256 random bits from install.ps1) together with
	-- per-call values. 64 hex characters is a valid PKCE verifier as it is.
	local function secureHex(label)
		return sha.sha256(table.concat({ bridge.entropySeed or "", label, tostring(os.time()), tostring(GetTime()),
			tostring(os.clock()), tostring({}), tostring(math.random()), randomHex(32) }, "|"))
	end
	local verifier = secureHex("verifier")
	local challenge = b64url(sha.hex_to_bin(sha.sha256(verifier)))
	local state = secureHex("state"):sub(1, 32)
	local authUrl = s_format(
		"https://www.pathofexile.com/oauth/authorize?client_id=pob&response_type=code&scope=%s&state=%s&code_challenge=%s&code_challenge_method=S256",
		table.concat(SCOPES, "%20"), state, challenge)

	auth.state, auth.url, auth.error = "starting", nil, nil
	-- Default: PoB opens the login page in the user's browser, as its own Import tab button does
	auth.openBrowser = args.openBrowser ~= false
	auth.expiresAt = os.time() + timeout
	local id = LaunchSubScript(patched, "", "ConPrintf,OpenURL,PoBMCP_AuthUrl", authUrl)
	if not id then
		auth.state, auth.error = "failed", "could not start the login listener"
		Fail("INTERNAL", auth.error)
	end
	launch.subScripts[id] = {
		type = "DOWNLOAD",
		callback = function(code, errMsg, gotState, port)
			finishLogin(code, errMsg, gotState, port, state, verifier)
		end,
	}
	syncImportTab("AUTHENTICATION", "Waiting for Path of Exile login (via Claude)...")
	return Defer(function()
		if auth.state == "pending" and auth.url then
			local res = {
				browserOpened = auth.openBrowser,
				expiresInSeconds = auth.expiresAt - os.time(),
				instructions = (auth.openBrowser and "Path of Building opened the pathofexile.com login page in the user's browser. "
					or "Give the user authUrl to open. ")
					.. "Ask them to sign in and press Authorize (the page then says 'Authentication Successful'), "
					.. "then call account_status or characters_list. If the browser did not open, call "
					.. "account_authorize(returnUrl=true) to get the link.",
			}
			if args.returnUrl or not auth.openBrowser then res.authUrl = auth.url end
			return true, res
		elseif auth.state == "failed" then
			Fail("AUTH_FAILED", auth.error or "login could not start")
		end
		return false
	end, 15000)
end

function api.account_logout()
	local a = poeApi()
	a:ResetDetails()
	auth.state, auth.url, auth.error = nil, nil, nil
	syncImportTab("AUTHENTICATION", "^xFFFF77Not authenticated")
	return { authorized = false }
end

---------------------------------------------------------------------------
-- Characters
---------------------------------------------------------------------------

local function requireAuth()
	if not isAuthorized() then
		Fail("AUTH_REQUIRED", "Not signed in to Path of Exile. Call account_authorize (PoB opens the login page in the "
			.. "user's browser), ask the user to authorize, and retry once they confirm.")
	end
end

-- Refresh an expired access token before any API request. PoB 0.23.1's PoEAPI:DownloadWithRateLimit crashes
-- ("attempt to index local 'response'", PoEAPI.lua:188) when the refresh fails, because DownloadWithRefresh then
-- calls back with a nil response. Validating first means a dead refresh token becomes AUTH_REQUIRED instead.
-- Returns a step function for Defer: nil while waiting, true when the token is usable; raises AUTH_REQUIRED.
-- After the crash above, PoB's rate limiter is left with a recorded request but no limits parsed, and its
-- NextRequestTime then blocks that policy until 2031 ("waiting for the first response"). If no request is in
-- flight and no limits were ever learned, the entry can only be such a leftover: clear it.
local POE_POLICIES = { "character-list-request-limit-poe2", "character-request-limit-poe2" }
local function unstickRateLimiter(a)
	local rl = a.rateLimiter
	if not rl then return end
	for _, policy in ipairs(POE_POLICIES) do
		local history = rl.requestHistory and rl.requestHistory[policy]
		local pending = rl.pendingRequests and rl.pendingRequests[policy]
		if rl.policies and rl.policies[policy] == nil and history and #(history.timestamps or {}) > 0
			and (not pending or #pending == 0) then
			rl.requestHistory[policy] = nil
			log("cleared stale rate-limiter state for %s", policy)
		end
	end
end

local function authValidator()
	local state = "start"
	return function()
		if state == "start" then
			state = "waiting"
			local a = poeApi()
			unstickRateLimiter(a)
			a:ValidateAuth(function(valid, updateSettings)
				if not valid then
					a:ResetDetails()
					state = "invalid"
				else
					if updateSettings then a:UpdateMain() end
					state = "ok"
				end
			end)
		end
		if state == "invalid" then
			syncImportTab("AUTHENTICATION", "^xFFFF77Not authenticated")
			Fail("AUTH_REQUIRED", "The stored Path of Exile login has expired and could not be refreshed. Call "
				.. "account_authorize (PoB opens the login page in the user's browser), ask the user to authorize, and retry.")
		end
		return state == "ok" or nil
	end
end

-- Every plain field GGG sends per character (name, class, level, league, current, experience, ...),
-- plus a flag for nested tables (the list endpoint doesn't send equipment/passives; those need character_import)
local function charSummary(c)
	local s = {}
	for k, v in pairs(c) do
		if type(k) == "string" and (type(v) == "string" or type(v) == "number" or type(v) == "boolean") then
			s[k] = v
		elseif type(k) == "string" and type(v) == "table" then
			s.hasNested = s.hasNested or {}
			t_insert(s.hasNested, k)
		end
	end
	return s
end

-- Fetch the character list through the Import tab; resolves to the list (or fails with PoB's status text)
local function fetchCharacterList(build, onDone)
	local importTab = build.importTab
	local validate = authValidator()
	local requested = false
	return Defer(function()
		if not requested then
			if not validate() then return false end
			requested = true
			importTab:DownloadCharacterList()
		end
		local mode = importTab.charImportMode
		if mode == "DOWNLOADCHARLIST" then return false end
		if mode == "SELECTCHAR" and importTab.lastCharList then
			bridge.charCache = { list = importTab.lastCharList, time = os.time() }
			return true, onDone(importTab.lastCharList)
		end
		local status = importTab.charImportStatus
		if type(status) == "function" then status = status() end
		status = strip(status or "")
		if mode == "AUTHENTICATION" then
			Fail("AUTH_REQUIRED", "Path of Exile login has expired or was revoked (" .. status .. "). Call account_authorize.")
		elseif status:find("too fast") then
			Fail("RATE_LIMITED", status)
		end
		Fail("POE_API", status ~= "" and status or ("character list request ended in state " .. tostring(mode)))
	end, 60000)
end

function api.characters_list(args)
	local build = currentBuild()
	requireAuth()
	local function shape(list, cachedAgo)
		local res = {}
		for _, c in ipairs(list) do
			if not args.league or (c.league or ""):lower() == args.league:lower() then
				t_insert(res, charSummary(c))
			end
		end
		table.sort(res, function(a, b) return (a.level or 0) > (b.level or 0) end)
		return { count = #res, characters = res, cachedSecondsAgo = cachedAgo }
	end
	-- cached=true: reuse the list fetched in the last 10 minutes instead of another (rate-limited) request
	if args.cached and bridge.charCache and os.time() - bridge.charCache.time < 600 then
		return shape(bridge.charCache.list, os.time() - bridge.charCache.time)
	end
	return fetchCharacterList(build, shape)
end

local function hasContent(build)
	local nodes = build.spec:CountAllocNodes()
	local items = 0
	for _, slot in pairs(build.itemsTab.slots) do
		if slot.selItemId and slot.selItemId ~= 0 then items = items + 1 end
	end
	return nodes > 0 or items > 0 or #build.skillsTab.socketGroupList > 0
end

-- Select `name` in the Import tab's character dropdown (all leagues); returns the list entry or nil
local function selectCharacter(importTab, name)
	importTab:BuildCharacterList(nil)
	local wanted = name:lower()
	for i, entry in ipairs(importTab.controls.charSelect.list) do
		if entry.char and entry.char.name and entry.char.name:lower() == wanted then
			importTab.controls.charSelect.selIndex = i
			return entry
		end
	end
end

function api.character_import(args)
	if not args.name then Fail("BAD_ARGS", "pass the character name (see characters_list)") end
	requireAuth()
	local target = args.target or "new"
	local parts = args.parts or "all"
	if parts ~= "all" and parts ~= "tree" and parts ~= "items" then Fail("BAD_ARGS", "parts must be all, tree or items") end

	local build = currentBuild(true)
	if target == "new" then
		if build and build.unsaved and args.onUnsaved ~= "discard" and args.onUnsaved ~= "save" then
			Fail("UNSAVED_CHANGES", s_format("The open build '%s' has unsaved changes. Ask the user, then retry with onUnsaved='save' or 'discard'.", tostring(build.buildName)))
		end
		if build and build.unsaved and args.onUnsaved == "save" then
			if not build.dbFileName then Fail("UNSAVED_CHANGES", "The open build has never been saved; save it first or pass onUnsaved='discard'.") end
			build:SaveDBFile()
		end
	elseif target == "current" then
		build = currentBuild()
		if hasContent(build) and not args.overwrite then
			Fail("WOULD_OVERWRITE", s_format("Importing into '%s' replaces its %s. Ask the user, then retry with overwrite=true, or use target='new'.",
				tostring(build.buildName), parts == "tree" and "passive tree" or parts == "items" and "items and skills" or "passive tree, items and skills"))
		end
	else
		Fail("BAD_ARGS", "target must be 'new' or 'current'")
	end

	local stage = target == "new" and "newbuild" or "prepare"
	local downloaded, importError, charEntry, before
	local listRequested = false
	local validate = authValidator()

	local newBuildRequested = false

	return Defer(function()
		local main = launch.main
		if not validate() then return false end
		if stage == "newbuild" then
			-- Only switch builds once the login is known to be usable
			if not newBuildRequested then
				newBuildRequested = true
				main:SetMode("BUILD", false, args.name)
				return false
			end
			if main.newMode or main.mode ~= "BUILD" then return false end
			local b = main.modes.BUILD
			if b.dbFileName or b.buildFlag then return false end
			build = b
			stage = "prepare"
			return false
		end
		local importTab = build.importTab
		if stage == "prepare" then
			-- Reuse the character list from characters_list if recent; else fetch it
			if not importTab.lastCharList and bridge.charCache and os.time() - bridge.charCache.time < 600 then
				importTab.lastCharList = bridge.charCache.list
			end
			charEntry = importTab.lastCharList and selectCharacter(importTab, args.name)
			if not charEntry then
				if listRequested then
					Fail("NOT_FOUND", "no character named '" .. args.name .. "' on this account (see characters_list)")
				end
				listRequested = true
				importTab:DownloadCharacterList()
				stage = "waitlist"
				return false
			end
			stage = "download"
		end
		if stage == "waitlist" then
			local mode = importTab.charImportMode
			if mode == "DOWNLOADCHARLIST" then return false end
			if mode ~= "SELECTCHAR" then
				local status = importTab.charImportStatus
				if type(status) == "function" then status = status() end
				Fail(mode == "AUTHENTICATION" and "AUTH_REQUIRED" or "POE_API", strip(status or "character list failed"))
			end
			bridge.charCache = { list = importTab.lastCharList, time = os.time() }
			stage = "prepare"
			return false
		end
		if stage == "download" then
			-- PoB's own "delete existing ..." checkboxes (default on, as in the GUI)
			importTab.controls.charImportTreeClearJewels.state = args.clearJewels ~= false
			importTab.controls.charImportItemsClearItems.state = args.clearItems ~= false
			importTab.controls.charImportItemsClearSkills.state = args.clearSkills ~= false
			before = headline(build)
			stage = "downloading"
			importTab:DownloadCharacter(function(charData)
				local ok, err = pcall(function()
					if parts == "all" or parts == "tree" then importTab:ImportPassiveTreeAndJewels(charData) end
					if parts == "all" or parts == "items" then importTab:ImportItemsAndSkills(charData) end
				end)
				if not ok then importError = tostring(err) end
				downloaded = true
			end)
			return false
		end
		if stage == "downloading" then
			if not downloaded then
				local mode = importTab.charImportMode
				if mode == "IMPORTING" then return false end
				-- DownloadCharacter returned without calling back: it failed
				local status = importTab.charImportStatus
				if type(status) == "function" then status = status() end
				status = strip(status or "")
				Fail(mode == "AUTHENTICATION" and "AUTH_REQUIRED" or (status:find("too fast") and "RATE_LIMITED" or "POE_API"), status)
			end
			if importError then Fail("IMPORT_FAILED", importError) end
			build.buildFlag = true
			build.viewMode = args.reveal == false and build.viewMode or "TREE"
			stage = "recalc"
			auth.importRevision = build.outputRevision
			return false
		end
		if stage == "recalc" then
			if build.buildFlag or build.outputRevision == auth.importRevision then return false end
			local status = importTab.charImportStatus
			if type(status) == "function" then status = status() end
			return true, {
				imported = args.name,
				parts = parts,
				target = target,
				build = api.state().build,
				importStatus = strip(status),
				changes = diff(before, headline(build)),
				note = target == "new" and "The imported build is not saved yet; use build_save(saveAs=...) if the user wants to keep it." or nil,
			}
		end
		return false
	end, 120000)
end

end
