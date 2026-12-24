-- lua/ask_agent/backends/deck.lua
---@brief deck backend: talks to a running StudyDeck instance over HTTP.
--
-- StudyDeck is a desktop app that owns its window, so a send is one HTTP request.
-- Unlike a terminal agent it *does* report its own turn lifecycle, and this backend
-- uses it: the SSE stream is parsed, the answer is handed back to the results module,
-- the turn id is remembered so it can be cancelled, and `GET /api/turns` covers
-- turns started in the app UI (or before this nvim started).
--
-- Where the app is: `<data-dir>/port`, a handshake the app writes at startup:
--
--   {"port": 61705, "pid": 66125, "api": 2,
--    "caps": ["turns","events","cancel","sessions",...], "token": "…"}
--
--   macOS  ~/Library/Application Support/dev.studydeck.app/port
--   XDG    $XDG_DATA_HOME/dev.studydeck.app/port
--
-- `caps` and `api` exist so this backend can degrade instead of guessing: an app
-- without `turns` gets the local (in-memory) lifecycle only, an app without `token`
-- gets no Authorization header. `token` is the bearer credential the app requires on
-- /api/* (written 0600 next to the DB, also handed to the SPA through the page).
--
-- Probe stays cheap: the poller runs every couple of seconds and the map/render path
-- calls it too, so it reads the handshake file and local state, and refreshes the
-- remote turn list in the background at most once every REMOTE_TTL.

local M = { id = "deck", label = "StudyDeck", needs_source = true }

---State per target id:
---  { state = "working" | "done" | "error" | "idle", msg?, ts?, task_id?, turn?, session?, answer? }
---@type table<string, table>
local inflight = {}
M._inflight = inflight -- tests drive transitions without a server

---Inflight state is per session when known, otherwise per cwd. A single target id
---(`deck`) used to serialize every project in this nvim instance; that made two
---independent StudyDeck sessions look busy to each other.
---@param target table|nil
---@return string
local function inflight_key(target)
	local sid = target and target.session_id
	if type(sid) == "string" and sid ~= "" then
		return "session:" .. sid
	end
	local cwd = target and target.cwd
	if type(cwd) == "string" and cwd ~= "" then
		return "cwd:" .. cwd
	end
	return "deck"
end
M._key = inflight_key -- tests use the same key without duplicating the rule

---Cumulative usage per inflight key, so the sidebar can show session tokens/cost.
---@type table<string, { input: number, output: number, cache_read: number, cache_write: number, cost: number, model?: string, provider?: string }>
local usage_totals = {}

---@param target table|nil
---@return number|nil
local function number_of(...)
	for i = 1, select("#", ...) do
		local value = select(i, ...)
		if value ~= nil then
			local n = tonumber(value)
			if n then
				return n
			end
		end
	end
end

---@param key string
---@param usage any
local function record_usage(key, usage)
	if type(usage) ~= "table" then
		return
	end
	local cost = usage.cost
	if type(cost) == "table" then
		cost = number_of(cost.total, cost.input, cost.output)
	end
	cost = number_of(cost, usage.total_cost, usage.cost_total)
	local entry = usage_totals[key]
	if not entry then
		entry = { input = 0, output = 0, cache_read = 0, cache_write = 0, cost = 0 }
		usage_totals[key] = entry
	end
	entry.input = entry.input + (number_of(usage.input, usage.input_tokens, usage.prompt_tokens) or 0)
	entry.output = entry.output + (number_of(usage.output, usage.output_tokens, usage.completion_tokens) or 0)
	entry.cache_read = entry.cache_read + (number_of(usage.cache_read, usage.cacheRead) or 0)
	entry.cache_write = entry.cache_write + (number_of(usage.cache_write, usage.cacheWrite) or 0)
	entry.cost = entry.cost + (cost or 0)
	local model = usage.model
	local provider = usage.provider
	if type(model) == "table" then
		provider = provider or model.provider
		model = model.id and ((type(model.provider) == "string" and model.provider ~= "" and (model.provider .. "/") or "") .. model.id)
			or model.name
	end
	if type(model) == "string" and model ~= "" then
		entry.model = model
	end
	if type(provider) == "string" and provider ~= "" then
		entry.provider = provider
	end
end

---@param key string
---@return table|nil
local function meta_for(key)
	local t = usage_totals[key]
	if not t then
		return nil
	end
	local meta = {}
	if t.model then
		meta.model = t.model
	end
	if t.provider then
		meta.provider = t.provider
	end
	if t.input ~= 0 or t.output ~= 0 or t.cache_read ~= 0 or t.cache_write ~= 0 then
		meta.tokens = {
			input = t.input,
			output = t.output,
			cache_read = t.cache_read,
			cache_write = t.cache_write,
		}
	end
	if t.cost ~= 0 then
		meta.cost = t.cost
	end
	if meta.model == nil and meta.provider == nil and meta.tokens == nil and meta.cost == nil then
		return nil
	end
	return meta
end

---How `vim.system` is reached; tests replace this to simulate curl.
---@type fun(args: string[], opts: table, cb: fun(res: table)): any
M._spawn = nil

---Turns the app knows about but this nvim did not start (cheap, cached snapshot).
local remote = { at = 0, fetching = false, turns = {} }
---cwd -> session id, learned from our own turns and from resolve.
local sessions = {}
---cwd -> last resolve attempt (ms), so an unbound project is not probed every tick.
local resolved_at = {}
---Remote refresh interval: longer than the state poll (2s) on purpose.
local REMOTE_TTL = 5000

local function now_ms()
	return math.floor(vim.uv.now())
end

local function spawn(args, opts, cb)
	local fn = M._spawn or vim.system
	return fn(args, opts, cb)
end

---@return string
function M.dir()
	if vim.fn.has("mac") == 1 then
		return vim.fs.joinpath(vim.env.HOME or "~", "Library/Application Support/dev.studydeck.app")
	end
	local base = vim.env.XDG_DATA_HOME
	if not base or base == "" then
		base = (vim.env.HOME or "~") .. "/.local/share"
	end
	return vim.fs.joinpath(base, "dev.studydeck.app")
end

---Read the handshake. No subprocess and no network here on purpose: callers render on
---every poll, and a backend that shells out while a test stubs vim.system breaks
---unrelated tests.
---@return table|nil
function M.handshake()
	local fd = io.open(M.dir() .. "/port", "r")
	if not fd then
		return nil
	end
	local raw = fd:read("*a") or ""
	fd:close()
	local ok, decoded = pcall(vim.json.decode, raw)
	if not ok or type(decoded) ~= "table" then
		return nil
	end
	local port = tonumber(decoded.port)
	if not port then
		return nil
	end
	local caps = {}
	for _, cap in ipairs(type(decoded.caps) == "table" and decoded.caps or {}) do
		caps[cap] = true
	end
	return {
		port = port,
		pid = tonumber(decoded.pid),
		api = tonumber(decoded.api) or 1,
		caps = caps,
		token = type(decoded.token) == "string" and decoded.token or nil,
	}
end

---Kept for callers written against the first version of this file.
---@return table|nil
function M.handle()
	return M.handshake()
end

---Is that pid still alive? uv.kill(pid, 0) only probes; EPERM still means it exists.
---@param pid integer|nil
---@return boolean
local function alive(pid)
	if not pid then
		return true -- an older app wrote no pid; trust the file
	end
	local ok, res = pcall(vim.uv.kill, pid, 0)
	return ok and res == 0
end

---The port the running app bound, or nil when it is not running (no file / process gone).
---@return integer|nil
function M.port()
	local hs = M.handshake()
	if not hs or not alive(hs.pid) then
		return nil
	end
	return hs.port
end

---Does the running app advertise a capability? A missing handshake speaks "old build".
---@param name string
---@return boolean
function M.supports(name)
	local hs = M.handshake()
	return hs ~= nil and hs.caps[name] == true
end

---@return boolean available, string? reason
function M.available()
	local hs = M.handshake()
	if not hs then
		return false, "StudyDeck 没在运行"
	end
	if not alive(hs.pid) then
		return false, "StudyDeck 的握手文件还在，但进程已经退出"
	end
	return true
end

local SELECTION_FILE = vim.fn.stdpath("cache") .. "/ask-agent/deck-targets.json"
local selection_cache
---@return table<string, table>
local function selections()
	if selection_cache then
		return selection_cache
	end
	selection_cache = {}
	if vim.fn.filereadable(SELECTION_FILE) == 1 then
		local ok, data = pcall(vim.json.decode, table.concat(vim.fn.readfile(SELECTION_FILE), "\n"))
		if ok and type(data) == "table" and type(data.cwd) == "table" then
			selection_cache = data.cwd
		end
	end
	return selection_cache
end

local function save_selection(cwd, value)
	local stored = {
		session_id = value.session_id,
		project_id = value.project_id,
		mode = value.mode,
	}
	selections()[cwd] = stored
	pcall(vim.fn.mkdir, vim.fn.fnamemodify(SELECTION_FILE, ":h"), "p")
	local fd = io.open(SELECTION_FILE, "w")
	if not fd then
		return
	end
	fd:write(vim.json.encode({ version = 1, cwd = selections() }))
	fd:close()
end

---@return table[]
function M.targets()
	local hs = M.handshake()
	if not hs or not alive(hs.pid) then
		return {}
	end
	local cwd = vim.fn.getcwd()
	local chosen = selections()[cwd]
	return {
		{
			id = "deck",
			label = M.label,
			cwd = cwd,
			port = hs.port,
			session_id = type(chosen) == "table" and chosen.session_id or nil,
			project_id = type(chosen) == "table" and chosen.project_id or nil,
			project_mode = type(chosen) == "table" and chosen.mode or nil,
			needs_session = true,
		},
	}
end

---Authorization header arguments for a handshake, or nothing for an old build.
---@param hs table
---@return string[]
local function auth_args(hs)
	if hs and hs.token and hs.token ~= "" then
		return { "-H", "Authorization: Bearer " .. hs.token }
	end
	return {}
end

---Best human-readable failure: a JSON `error` body, else curl's stderr.
---@param res table
---@return string
local function err_text(res)
	local out = (res and res.stdout or ""):gsub("%s+$", "")
	if out ~= "" then
		local ok, obj = pcall(vim.json.decode, out)
		if ok and type(obj) == "table" and type(obj.error) == "string" and obj.error ~= "" then
			return obj.error
		end
	end
	local why = ((res and res.stderr) or ""):gsub("%s+", " "):gsub("^%s+", ""):sub(1, 300)
	if why ~= "" then
		return why
	end
	return ("curl 退出码 " .. tostring(res and res.code))
end

---One async request. `cb(res|nil, spawn_err?)` always runs on the main loop.
---  - `--fail-with-body` turns HTTP 4xx/5xx into a non-zero exit while keeping the JSON
---    body: without it every rejected request (401 stale token, 409 session busy) looked
---    like a finished turn; with it the app's own message reaches the user.
---  - `--max-time` guards a hung socket; a turn has no *short* timeout.
---@param hs table handshake (port, token)
---@param method string
---@param path string
---@param opts { body?: string, timeout?: integer, cb: fun(res: table|nil, err: string|nil) }|nil
---@return boolean started
local function request(hs, method, path, opts)
	opts = opts or {}
	local cb = opts.cb or function() end
	local args = {
		"curl",
		"-sS",
		"--fail-with-body",
		"-N",
		"--max-time",
		tostring(opts.timeout or 10),
		"-X",
		method,
		("http://127.0.0.1:%d%s"):format(hs.port, path),
	}
	vim.list_extend(args, auth_args(hs))

	local tmp
	if opts.body ~= nil then
		tmp = vim.fn.tempname()
		if vim.fn.writefile({ opts.body }, tmp) ~= 0 then
			vim.schedule(function()
				cb(nil, "写临时文件失败")
			end)
			return false
		end
		vim.list_extend(args, { "-H", "Content-Type: application/json", "--data-binary", "@" .. tmp })
	end

	local ok, proc = pcall(spawn, args, { text = true }, function(res)
		if tmp then
			pcall(vim.fn.delete, tmp)
		end
		vim.schedule(function()
			cb(res)
		end)
	end)
	if not ok then
		if tmp then
			pcall(vim.fn.delete, tmp)
		end
		vim.schedule(function()
			cb(nil, tostring(proc))
		end)
		return false
	end
	return proc ~= nil
end

---Pick a project/conversation for this cwd and remember it for later sends.
---@param cwd string|nil
---@param cb fun(target: table|nil, err: string|nil)
function M.choose(cwd, cb)
	cwd = cwd or vim.fn.getcwd()
	local hs = M.handshake()
	if not hs or not alive(hs.pid) then
		cb(nil, "StudyDeck 没在运行")
		return
	end
	request(hs, "GET", "/api/ask-targets", {
		timeout = 10,
		cb = function(res)
			if not res then
				cb(nil, "无法读取 StudyDeck 目标")
				return
			end
			if res.code ~= 0 then
				cb(nil, err_text(res))
				return
			end
			local ok, data = pcall(vim.json.decode, res.stdout)
			if not ok or type(data) ~= "table" then
				cb(nil, "ask-targets 返回不是 JSON")
				return
			end
			local items = {}
			for _, project in ipairs(data.projects or {}) do
				local pname = project.title or "未命名项目"
				for _, session in ipairs(project.sessions or {}) do
					items[#items + 1] = {
						kind = "session",
						project_id = project.id,
						session_id = session.id,
						label = pname .. " / " .. (session.title or "未命名对话"),
						detail = (session.messages or 0) .. " 条消息",
					}
				end
				items[#items + 1] = {
					kind = "new",
					project_id = project.id,
					label = pname .. " / ＋ 新建对话",
					detail = "发送时新建",
				}
			end
			for _, session in ipairs(data.loose or {}) do
				items[#items + 1] = {
					kind = "session",
					session_id = session.id,
					label = "未归类对话 / " .. (session.title or "未命名对话"),
					detail = (session.messages or 0) .. " 条消息",
				}
			end
			if #items == 0 then
				cb(nil, "StudyDeck 里还没有项目或对话")
				return
			end
			for i, item in ipairs(items) do
				item.index = i
			end
			vim.ui.select(items, {
				prompt = "StudyDeck 发送到哪个对话？",
				format_item = function(item)
					return ("#%d %s  %s"):format(item.index or 0, item.label, item.detail or "")
				end,
			}, function(item)
				if not item then
					return
				end
				local chosen = {
					label = item.label,
					session_id = item.session_id,
					project_id = item.project_id,
					mode = item.kind == "new" and "new" or nil,
				}
				save_selection(cwd, chosen)
				cb(chosen, nil)
			end)
		end,
	})
end

---Resolve a cwd to the app's bound session without creating one.
---@param cwd string|nil
---@param cb fun(result: table|nil, err: string|nil)
---@return boolean started
function M.resolve(cwd, cb)
	cb = cb or function() end
	cwd = cwd or vim.fn.getcwd()
	local hs = M.handshake()
	if not hs then
		cb(nil, "StudyDeck 没在运行")
		return false
	end
	local path = "/api/sessions/resolve?cwd=" .. vim.uri_encode(cwd)
	request(hs, "GET", path, {
		timeout = 3,
		cb = function(res, spawn_err)
			if not res then
				cb(nil, spawn_err or "无法启动 curl")
				return
			end
			if res.code ~= 0 then
				cb(nil, err_text(res))
				return
			end
			local ok, obj = pcall(vim.json.decode, res.stdout or "")
			if not ok or type(obj) ~= "table" then
				cb(nil, "resolve 返回不是 JSON")
				return
			end
			if type(obj.session_id) == "string" and obj.session_id ~= "" then
				sessions[cwd] = obj.session_id
			end
			cb(obj)
		end,
	})
	return true
end

---Fold an SSE body into what this backend cares about. The app writes `data: <json>`
---per event, with `id:` sequence lines; deltas carry text, `error`/`cancelled` are
---terminal failures, `turn_started` carries the ids used for cancel and replay.
---@param body string|nil
---@return table { turn?, session?, text, error?, cancelled?, ended, usage? }
local function fold_events(body)
	local out = { text = "", ended = false }
	for chunk in tostring(body or ""):gmatch("[^\r\n]+[\r\n]+[^\r\n]*") do
		-- chunks are separated by a blank line; accept both \n\n and \r\n\r\n
		local data = {}
		for line in (chunk .. "\n"):gmatch("([^\n]*)\n") do
			local value = line:match("^data:%s?(.*)$")
			if value then
				data[#data + 1] = value
			end
		end
		if #data > 0 then
			local ok, ev = pcall(vim.json.decode, table.concat(data, "\n"))
			if ok and type(ev) == "table" then
				local kind = ev.type
				if kind == "turn_started" then
					out.turn = ev.turn_id or out.turn
					out.session = ev.session_id or out.session
				elseif kind == "delta" then
					out.text = out.text .. (ev.text or "")
				elseif kind == "error" then
					out.error = ev.message or "agent 报错"
				elseif kind == "cancelled" then
					out.cancelled = true
					out.error = nil
				elseif kind == "done" then
					out.usage = ev.usage
				elseif kind == "end" then
					out.ended = true
				end
			end
		end
	end
	return out
end

---Record the outcome for the task that produced it (if `results = true`, the text is
---kept with the question; the task itself always leaves `running`).
---@param rec table
---@param status string "done" | "error"
local function settle_task(rec, status)
	local task_id = rec.task_id
	if not task_id then
		return
	end
	if status == "done" and rec.answer and rec.answer ~= "" then
		pcall(function()
			require("ask_agent.results").record({ task_id = task_id, text = rec.answer, ts = os.time() * 1000 })
		end)
	end
	pcall(function()
		require("ask_agent.state").complete_task(task_id, status)
	end)
end

---Finish a send: local state first (probe reads it), then the task bookkeeping.
---@param rec table
---@param state string
---@param msg string|nil
---@param task_status string|nil "done" | "error"; nil leaves the task alone
local function finish(rec, state, msg, task_status)
	rec.state = state
	rec.msg = msg
	rec.ts = os.time()
	if task_status then
		settle_task(rec, task_status)
	end
end

---Deliver already-rendered text. Returns immediately; the outcome lands in probe().
---@param target table
---@param text string
---@param opts { task_id?: string }|nil
---@return boolean ok, string? err
function M.send(target, text, opts)
	local hs = M.handshake()
	local port = (target and target.port) or (hs and hs.port)
	if not port then
		return false, "StudyDeck 没在运行"
	end
	local key = inflight_key(target)
	local cwd = (target and target.cwd) or vim.fn.getcwd()
	local origin = hs or { port = port }

	-- First send from a cwd has no chosen conversation yet: ask once, then remember.
	-- This also covers <leader>aq auto-picking deck without showing :AskAgentTarget.
	local has_explicit = (target and (target.session_id or target.project_id)) or (opts and opts.session_id)
	if not has_explicit then
		M.choose(cwd, function(chosen)
			if not chosen then
				vim.notify("[ask_agent] 未选择 StudyDeck 项目/对话", vim.log.levels.WARN)
				return
			end
			target = target or { id = "deck", cwd = cwd, port = port }
			target.session_id = chosen.session_id
			target.project_id = chosen.project_id
			target.project_mode = chosen.mode
			M.send(target, text, opts)
		end)
		return true
	end

	-- The app runs one turn per session (and a session is picked by cwd), so a second
	-- send to the same session would be rejected there anyway: refuse here, before the
	-- round trip.
	local prev = inflight[key]
	if prev and prev.state == "working" then
		return false, "上一轮还在运行（先 :AskAgentCancel 或等它结束）"
	end

	-- A new table identity per send: a late callback from a superseded send can still
	-- settle its own task, but it cannot overwrite the state of the current one.
	local rec = {
		state = "working",
		ts = os.time(),
		task_id = opts and opts.task_id,
		cwd = cwd,
	}
	inflight[key] = rec

	local explicit_session = (target and target.session_id) or (opts and opts.session_id)
	local body = { text = text, cwd = cwd }
	if type(explicit_session) == "string" and explicit_session ~= "" then
		body.target = { kind = "session", id = explicit_session }
	elseif target and type(target.project_id) == "string" and target.project_id ~= "" then
		body.target = {
			kind = "project",
			id = target.project_id,
			mode = target.project_mode == "new" and "new" or "reuse",
		}
	end
	body = vim.json.encode(body)
	request(origin, "POST", "/api/ask", {
		body = body,
		timeout = 1800,
		cb = function(res, spawn_err)
			if not res then
				finish(rec, "error", spawn_err or "无法启动 curl", "error")
				return
			end
			if res.code ~= 0 then
				finish(rec, "error", err_text(res), "error")
				return
			end
			local folded = fold_events(res.stdout)
			rec.turn = folded.turn or rec.turn
			rec.session = folded.session or rec.session
			rec.answer = folded.text
			rec.usage = folded.usage
			record_usage(key, folded.usage)
			if type(rec.session) == "string" and rec.session ~= "" then
				local chosen = selections()[cwd]
				if type(chosen) == "table" then
					chosen.session_id = rec.session
					chosen.project_id = nil
					chosen.mode = nil
					save_selection(cwd, chosen)
				end
			end
			if rec.session and rec.cwd then
				sessions[rec.cwd] = rec.session
			end
			if folded.error then
				finish(rec, "error", folded.error, "error")
			elseif folded.cancelled then
				-- the user asked for it: not a failure, just an ending without an answer
				finish(rec, "idle", "已取消", "done")
			elseif not folded.ended then
				finish(rec, "error", "连接中断：没收到 end 事件", "error")
			else
				finish(rec, "done", nil, "done")
			end
		end,
	})

	return true
end

---Which of the app's running turns belongs to this target's session?
---@param target table
---@return table|nil
local function remote_turn(target)
	local sid = (target and target.session_id) or (target and target.cwd and sessions[target.cwd])
	if not sid then
		-- Without a known session there is no safe attribution: do not claim someone
		-- else's turn. The next send learns the session from turn_started.
		return nil
	end
	for _, turn in ipairs(remote.turns) do
		if turn.state == "running" and turn.session_id == sid then
			return turn
		end
	end
	return nil
end

---Refresh the cached `GET /api/turns?active=1` in the background (cheap + at most REMOTE_TTL).
---@param hs table
local function refresh_remote(hs)
	if remote.fetching or now_ms() - remote.at < REMOTE_TTL then
		return
	end
	remote.fetching = true
	request(hs, "GET", "/api/turns?active=1", {
		timeout = 3,
		cb = function(res)
			remote.fetching = false
			remote.at = now_ms()
			if not res or res.code ~= 0 then
				remote.turns = {}
				return
			end
			local ok, obj = pcall(vim.json.decode, res.stdout or "")
			if ok and type(obj) == "table" and type(obj.turns) == "table" then
				remote.turns = obj.turns
			else
				remote.turns = {}
			end
		end,
	})
end

---Ask the app to stop a running turn. Resolution order: the turn this nvim started,
---then whatever `GET /api/turns` reports for this target's session.
---@param target table
---@param cb fun(ok: boolean, err: string|nil)|nil
---@return boolean started, string? err
function M.cancel(target, cb)
	cb = cb or function() end
	local hs = M.handshake()
	if not hs then
		return false, "StudyDeck 没在运行"
	end
	local key = inflight_key(target)
	local rec = inflight[key]

	local function post(turn_id)
		request(hs, "POST", "/api/turns/" .. turn_id .. "/cancel", {
			timeout = 5,
			cb = function(res, spawn_err)
				if not res then
					cb(false, spawn_err or "无法启动 curl")
				elseif res.code ~= 0 then
					cb(false, err_text(res))
				else
					cb(true)
				end
			end,
		})
	end

	if rec and rec.turn then
		post(rec.turn)
		return true
	end
	if not M.supports("turns") then
		return false, "这个 StudyDeck 版本不支持取消"
	end
	request(hs, "GET", "/api/turns?active=1", {
		timeout = 3,
		cb = function(res)
			if not res then
				cb(false, "无法启动 curl")
				return
			end
			if res.code ~= 0 then
				cb(false, err_text(res))
				return
			end
			local ok, obj = pcall(vim.json.decode, res.stdout or "")
			local turns = ok and type(obj) == "table" and type(obj.turns) == "table" and obj.turns or {}
			local sid = (target and target.session_id) or (target and target.cwd and sessions[target.cwd])
			if not sid then
				cb(false, "还不知道当前会话；先发一轮或指定 session_id")
				return
			end
			local found = nil
			for _, turn in ipairs(turns) do
				if turn.state == "running" and turn.session_id == sid then
					found = turn
					break
				end
			end
			if not found then
				cb(false, "没有正在运行的轮次")
				return
			end
			post(found.id)
		end,
	})
	return true
end

---Live state for pickers, the dashboard and the state layer.
---Done/error are reported explicitly (the state layer does not have to infer them),
---and a turn the app itself is running shows up as working as well.
---@param target table
---@return table
function M.probe(target)
	local key = inflight_key(target)
	local rec = inflight[key]
	local meta = meta_for(key)
	if rec then
		if rec.state == "working" then
			return { running = true, state = "working", explicit = true, meta = meta }
		end
		if rec.state == "idle" and rec.msg then
			-- report the reason once, then let the remote snapshot take over again
			local msg = rec.msg
			rec.msg = nil
			return { running = true, state = "idle", msg = msg, explicit = true, meta = meta }
		end
		if rec.state == "error" then
			-- report once, then fall back to idle so a single failure does not stick
			local msg = rec.msg
			rec.state = "idle"
			rec.msg = nil
			return { running = true, state = "error", msg = msg, explicit = true, meta = meta }
		end
	end
	local hs = M.handshake()
	if hs and not alive(hs.pid) then
		return { running = false }
	end
	-- After a restart the local session cache is empty. Ask the app once per cwd
	-- (throttled) so remote turns can still be attributed to the right session.
	local cwd = target and target.cwd
	if hs and cwd and hs.caps.resolve and not sessions[cwd] then
		local last = resolved_at[cwd] or 0
		if now_ms() - last > 30000 then
			resolved_at[cwd] = now_ms()
			M.resolve(cwd, function() end)
		end
	end
	if hs and hs.caps.turns then
		refresh_remote(hs)
		if remote_turn(target) then
			return { running = true, state = "working", explicit = true, meta = meta }
		end
	end
	if rec and rec.state == "done" then
		return { running = true, state = "done", explicit = true, meta = meta }
	end
	return { running = true, state = "idle", explicit = true, meta = meta }
end

return M
