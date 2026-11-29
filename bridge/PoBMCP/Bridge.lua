-- pob-mcp bridge: a localhost JSON-lines server living inside the PoB GUI.
--
-- Threading model
--   * A PoB subscript (own thread, own Lua state) owns the socket and does blocking I/O.
--   * Each request line is handed to the main thread through a synchronous sub-call,
--     PoBMCP_Handle(line), which runs between frames with full access to PoB's state.
--   * A live subscript also stops SimpleGraphic from skipping OnFrame while the window is
--     unfocused/minimized (ui_main.cpp only skips frames when no subscript is active).
--   * Commands that need PoB to run a frame first (opening a build, recalculating) return a
--     deferred result; the subscript polls PoBMCP_Poll(key) until it is ready.
--
-- Protocol: one JSON object per line, both directions.
--   request  {"id": any, "token": "...", "cmd": "name", "args": {...}}
--   response {"id": any, "ok": true, "result": ...} | {"id": any, "ok": false, "error": "...", "code": "..."}
-- A line that is not valid JSON or carries the wrong token closes the connection.

local dkjson = require("dkjson")

local M = {}

-- POB_MCP_PORT lets a second (test) PoB run next to the user's own
local PORT = tonumber(os.getenv("POB_MCP_PORT") or "") or 49100
local DEFER_TIMEOUT_MS = 60000

local scriptDir
local dataDir
local token
local api
local logFile
local deferred = {}
local nextDeferKey = 0
local serverStarted = false
local restartAt
local serverId

local function log(fmt, ...)
	local line = os.date("%Y-%m-%d %H:%M:%S ") .. string.format(fmt, ...)
	if logFile then
		logFile:write(line, "\n")
		logFile:flush()
	end
end
M.log = log

local function readFile(path)
	local f = io.open(path, "rb")
	if not f then return nil end
	local text = f:read("*a")
	f:close()
	return text
end

local function loadApi()
	local chunk, err = loadfile(scriptDir .. "/PoBMCP/Api.lua")
	if not chunk then error(err) end
	return chunk()(M)
end

local function encode(tbl)
	return dkjson.encode(tbl)
end

-- Values that tell the subscript what to do with the connection. JSON responses always start
-- with "{", so these can't collide. (No NUL bytes: SimpleGraphic passes subscript strings as C strings.)
local CLOSE = "#CLOSE"
local WAIT = "#WAIT"
local DEFER_PREFIX = "#DEFER:"

-- A handler may return M.Defer(fn): fn() is called once per frame until it returns true, result.
local DeferMeta = {}
function M.Defer(fn, timeoutMs)
	return setmetatable({ fn = fn, timeoutMs = timeoutMs or DEFER_TIMEOUT_MS }, DeferMeta)
end

-- Errors raised as M.Fail(code, message) reach the client with that code
local FailMeta = {}
function M.Fail(code, message)
	error(setmetatable({ code = code, message = message }, FailMeta), 0)
end

local function errorResponse(id, err, traceback)
	if getmetatable(err) == FailMeta then
		return encode({ id = id, ok = false, code = err.code, error = err.message })
	end
	log("error: %s\n%s", tostring(err), traceback or "")
	return encode({ id = id, ok = false, code = "INTERNAL", error = tostring(err), traceback = traceback })
end

-- Returns true, <all handler results> or false, <error response JSON>
local function runHandler(id, fn, ...)
	local traceback
	local args = { n = select("#", ...), ... }
	local results = { xpcall(function() return fn(unpack(args, 1, args.n)) end, function(e)
		traceback = debug.traceback()
		return e
	end) }
	if not results[1] then
		return false, errorResponse(id, results[2], traceback)
	end
	return unpack(results, 1, table.maxn(results))
end

local function settle(id, ok, res)
	if not ok then
		return res
	end
	if getmetatable(res) == DeferMeta then
		nextDeferKey = nextDeferKey + 1
		local key = tostring(nextDeferKey)
		deferred[key] = { id = id, fn = res.fn, deadline = GetTime() + res.timeoutMs }
		return DEFER_PREFIX .. key
	end
	return encode({ id = id, ok = true, result = res })
end

-- Main thread, called from the subscript via launch:OnSubCall
function PoBMCP_Handle(line)
	local req = dkjson.decode(line)
	if M.debug then log("handle %s", tostring(type(req) == "table" and req.cmd)) end
	if type(req) ~= "table" or type(req.cmd) ~= "string" then
		log("rejected non-JSON request line")
		return CLOSE
	end
	if req.token ~= token then
		log("rejected request with bad token (cmd=%s)", tostring(req.cmd))
		return CLOSE
	end
	if req.cmd == "reload" then
		local ok, res = runHandler(req.id, loadApi)
		if ok then
			api = res
			return encode({ id = req.id, ok = true, result = { reloaded = true } })
		end
		return res
	end
	local handler = api[req.cmd]
	if not handler then
		return encode({ id = req.id, ok = false, code = "UNKNOWN_COMMAND", error = "unknown command: " .. req.cmd })
	end
	return settle(req.id, runHandler(req.id, handler, req.args or {}))
end

function PoBMCP_Poll(key)
	local entry = deferred[key]
	if not entry then
		return encode({ ok = false, code = "INTERNAL", error = "unknown deferred key" })
	end
	if entry.result then
		deferred[key] = nil
		return entry.result
	end
	return WAIT
end

-- Runs every frame on the main thread, after PoB's own OnFrame
local function processDeferred()
	for key, entry in pairs(deferred) do
		if not entry.result then
			local ok, done, result = runHandler(entry.id, entry.fn)
			if not ok then
				entry.result = done
			elseif done then
				entry.result = settle(entry.id, true, result)
				if entry.result:sub(1, #DEFER_PREFIX) == DEFER_PREFIX then
					-- A deferred step returned another deferred: chain it under the same key
					local innerKey = entry.result:sub(#DEFER_PREFIX + 1)
					deferred[key] = deferred[innerKey]
					deferred[innerKey] = nil
				end
			elseif GetTime() > entry.deadline then
				entry.result = encode({ id = entry.id, ok = false, code = "TIMEOUT", error = "timed out waiting for Path of Building" })
			end
		end
	end
end

local serverScript = [[
local port, closeMark, waitMark, deferPrefix, traceFile = ...
local socket = require("socket")
local trace = function() end
if traceFile and traceFile ~= "" then
	trace = function(msg)
		local f = io.open(traceFile, "a")
		if f then f:write(os.date("%H:%M:%S "), "[server] ", msg, "\n") f:close() end
	end
end
-- Several clients at once (e.g. two Claude sessions, or a test driver next to Claude): select() over the
-- listening socket and all clients; each complete line is handled in turn. Commands still run one at a time
-- on PoB's main thread, so a long command makes the others wait, but nobody is locked out.
local function handleLine(client, line)
	local res = PoBMCP_Handle(line)
	trace("handled -> " .. tostring(res and res:sub(1, 40)))
	if res == closeMark then return false end
	if res:sub(1, #deferPrefix) == deferPrefix then
		local key = res:sub(#deferPrefix + 1)
		repeat
			socket.sleep(0.02)
			res = PoBMCP_Poll(key)
		until res ~= waitMark
	end
	client:settimeout(10) -- large replies may need several writes
	local ok, sendErr = client:send(res .. "\n")
	client:settimeout(0)
	trace("sent " .. tostring(ok) .. " " .. tostring(sendErr))
	return ok ~= nil
end

local function run()
	local server = assert(socket.tcp4())
	server:setoption("reuseaddr", true)
	assert(server:bind("127.0.0.1", port))
	assert(server:listen(8))
	local clients = {} -- list of { sock = <socket>, partial = <string|nil> }
	while true do
		local readers = { server }
		for _, c in ipairs(clients) do readers[#readers + 1] = c.sock end
		local ready = socket.select(readers, nil, nil)
		for _, s in ipairs(ready) do
			if s == server then
				local client, acceptErr = server:accept()
				trace("accept " .. tostring(client) .. " " .. tostring(acceptErr))
				if client then
					client:settimeout(0)
					client:setoption("tcp-nodelay", true)
					clients[#clients + 1] = { sock = client }
				end
			else
				local entry, index
				for i, c in ipairs(clients) do if c.sock == s then entry, index = c, i end end
				if entry then
					local keep = true
					-- Read every complete line that has arrived
					while keep do
						local line, recvErr, partial = s:receive("*l", entry.partial)
						if line then
							entry.partial = nil
							trace("recv " .. #line)
							keep = handleLine(s, line)
						elseif recvErr == "timeout" then
							entry.partial = partial
							break
						else
							trace("recv end " .. tostring(recvErr))
							keep = false
						end
					end
					if not keep then
						s:close()
						table.remove(clients, index)
					end
				end
			end
		end
	end
end
local ok, err = pcall(run)
return "server stopped: " .. tostring(err)
]]

local function startServer()
	local traceFile = os.getenv("POB_MCP_DEBUG") == "1" and (dataDir .. "/bridge-trace.log") or ""
	local id = LaunchSubScript(serverScript, "PoBMCP_Handle,PoBMCP_Poll", "ConPrintf", PORT, CLOSE, WAIT, DEFER_PREFIX, traceFile)
	if not id then
		log("LaunchSubScript failed")
		restartAt = GetTime() + 5000
		return
	end
	serverId = id
	launch:RegisterSubScript(id, function(msg)
		log("%s; restarting in 5s", tostring(msg))
		restartAt = GetTime() + 5000
	end)
	log("server listening on 127.0.0.1:%d (subscript %s)", PORT, tostring(id))
end

function M.Install(dir)
	scriptDir = dir
	dataDir = (os.getenv("APPDATA") or ".") .. "/pob-mcp"
	logFile = io.open(dataDir .. "/bridge.log", "a")
	token = readFile(dataDir .. "/token")
	token = token and token:match("^%s*(%S+)%s*$")
	if not token then
		log("no token file at %s/token; bridge disabled (run install.ps1)", dataDir)
		return
	end
	M.scriptDir = scriptDir
	M.debug = os.getenv("POB_MCP_DEBUG") == "1"
	api = loadApi()

	local origOnFrame = launch.OnFrame
	function launch:OnFrame()
		origOnFrame(self)
		if not serverStarted and self.main then
			serverStarted = true
			startServer()
		elseif restartAt and GetTime() > restartAt then
			restartAt = nil
			startServer()
		end
		if next(deferred) then
			processDeferred()
		end
	end
	log("bridge installed (PoB %s %s)", tostring(launch.versionNumber), tostring(launch.versionBranch))
end

return M
