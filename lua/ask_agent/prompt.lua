-- lua/ask_agent/prompt.lua
---@brief Reverse channel: an agent running outside nvim asks, nvim answers.
--
-- Everything else in this plugin is nvim -> agent (deliver a question, read the
-- result back). This module is the other half of a conversation: the agent hits
-- a decision it must not take alone -- "run this command?", "which file did you
-- mean?" -- and asks nvim, which renders a card and sends one answer back.
--
-- It is still the same transport, not a runtime: nothing here starts, owns or
-- reads the agent. The agent is already running, it just waits (with its own
-- timeout) for a line of JSON to show up.
--
-- Wire shape (deliberately the same as pi's `extension_ui_request`, so a future
-- ACP/RPC client can reuse the card without touching this file):
--
--   bridge action "prompt": { id?: string, key?: string, method: "select"|"confirm"
--                             |"input"|"editor", title: string, message?: string,
--                             options?: string[], placeholder?: string,
--                             timeout?: integer (ms) }
--   -> { ok = true, action = "prompt", id = <id>, status = "pending"|"duplicate" }
--
--   bridge action "answer": answers programmatically, same payload the card sends
--   bridge action "pending": what is still waiting
--
-- The answer is written to <cache>/ask-agent/answers/<id>.json (atomic rename),
-- which any agent can poll; the file is the contract, the card is just one
-- client of it. A backend that can take answers some other way may expose
-- `respond(target, id, answer)` and it is called too.

local M = {}

local notify = require("ask_agent.notify")

local function cache_dir()
	local cache = os.getenv("XDG_CACHE_HOME") or (os.getenv("HOME") .. "/.cache")
	return cache .. "/ask-agent/answers"
end

---Where answer files are written. Agents poll this directory.
M.dir = cache_dir()
---Open the card as soon as a request arrives (tests turn this off).
M.auto_open = true
---How long a request without its own `timeout` keeps a card around.
M.ttl = 10 * 60 * 1000
---Grace period after the agent's own timeout: the agent resolves first, we only
---drop the card afterwards, so the two can never disagree about who answered.
M.grace = 2000

---@type table<string, table>
local entries = {}
---@type string[] insertion order, so the card can page through requests
local order = {}
---@type table<string, integer> id -> resolve time, for idempotent replays
local resolved = {}
local LISTENERS = {}
local ensured = false
local ui = { win = nil, buf = nil, ns = nil, id = nil }
---Set once the card code exists: after an answer, the card must step aside on
---its own, but only if it is the one showing that request.
local refresh_card
---VimLeavePre answers everything at once; do not open a window on the way out.
local leaving = false
---A request that arrived mid-typing: do not yank the user out of insert mode.
local deferred
---Card expiry timer, defined below: a rejected local answer has to re-arm it.
local arm_timer
local HIGHLIGHTS = false

local function now()
	return vim.uv.now()
end

local function uid()
	return string.format("%x-%x", math.floor(vim.uv.hrtime() / 1000) % 1e12, math.random(0, 0xffffff))
end

local function emit(event, entry)
	for _, fn in ipairs(LISTENERS[event] or {}) do
		pcall(fn, entry)
	end
end

---Subscribe to card events: "opened" | "resolved" | "expired" | "cancelled".
---@param event string
---@param fn fun(entry: table)
---@return fun() unsubscribe
function M.on(event, fn)
	LISTENERS[event] = LISTENERS[event] or {}
	table.insert(LISTENERS[event], fn)
	return function()
		for i, f in ipairs(LISTENERS[event] or {}) do
			if f == fn then
				table.remove(LISTENERS[event], i)
				return
			end
		end
	end
end

local function file_id(id)
	return (id:gsub("[^%w%-_%.]", "_"))
end

---Write one answer file atomically (readers never see a half-written JSON).
---@param e table
local function write_answer(e)
	pcall(vim.fn.mkdir, M.dir, "p")
	local path = M.dir .. "/" .. file_id(e.id) .. ".json"
	local tmp = path .. ".tmp"
	local f = io.open(tmp, "w")
	if not f then
		return false, "cannot write " .. tmp
	end
	f:write(vim.json.encode({
		id = e.id,
		key = e.key,
		method = e.method,
		answer = e.answer,
		ts = os.time(),
	}))
	f:close()
	local ok, err = vim.uv.fs_rename(tmp, path)
	if not ok then
		pcall(os.remove, tmp)
		return false, tostring(err)
	end
	return true
end

---A backend may take the answer its own way (`respond`); the file above always
---happens, so a backend without the hook still works.
---@param e table
---@return boolean ok, string|nil err
local function respond(e)
	if not e.key then
		return not e.local_only, e.local_only and "this card has no agent to answer" or nil
	end
	local ok, mod, target = pcall(function()
		local state = require("ask_agent.state")
		local rec = state.get(e.key)
		if not rec then
			return nil, nil
		end
		local _, t = state.resolve(rec)
		return require("ask_agent.backends").get(rec.backend), t
	end)
	if not ok then
		return not e.local_only, tostring(mod)
	end
	if not mod or type(mod.respond) ~= "function" or not target then
		if e.local_only then
			return false, "this backend cannot take an answer from the card"
		end
		return true
	end
	local ok2, sent, why = pcall(mod.respond, target, e.id, e.answer)
	if not ok2 then
		return false, tostring(sent)
	end
	if sent == false then
		return false, why or "the answer could not be delivered"
	end
	return true
end

-- ---------------------------------------------------------------- the answer

---Normalise the payload into exactly one of {value}, {confirmed}, {cancelled}.
---@param e table
---@param payload table
---@return table|nil answer, string|nil err
local function normalize(e, payload)
	if payload.cancelled then
		return { cancelled = true }
	end
	if e.method == "confirm" then
		if type(payload.confirmed) == "boolean" then
			return { confirmed = payload.confirmed }
		end
		if type(payload.value) == "string" then
			local v = payload.value:lower()
			if v == "y" or v == "yes" or v == "allow" or v == "true" then
				return { confirmed = true }
			end
			if v == "n" or v == "no" or v == "block" or v == "deny" or v == "false" then
				return { confirmed = false }
			end
			return nil, "confirm expects yes/no, got " .. payload.value
		end
		return nil, "confirm expects {confirmed=bool}"
	end
	local index = tonumber(payload.index)
	local value = payload.value
	if value == nil and index and e.options then
		value = e.options[index]
	end
	if type(value) ~= "string" then
		return nil,
			(e.method == "select") and "select expects {value=<option>} or {index=n}" or "input expects {value=string}"
	end
	if e.method == "select" and e.options then
		local ok = false
		for i, o in ipairs(e.options) do
			if o == value then
				ok = true
				index = index or i
				break
			end
		end
		if not ok then
			return nil, ("%q is not one of the options"):format(value)
		end
	end
	return { value = value, index = index }
end

---Answer a pending request. Idempotent: answering an id twice fails the second
---time instead of sending a second answer to the agent.
---@param id string
---@param payload { value?: string, index?: integer, confirmed?: boolean, cancelled?: boolean }
---@return boolean ok, string|nil err
function M.answer(id, payload)
	local e = entries[id]
	if not e then
		return false, "unknown or pruned prompt: " .. tostring(id)
	end
	if e.status ~= "pending" then
		return false, "prompt is already " .. e.status
	end
	local answer, err = normalize(e, payload or {})
	if not answer then
		return false, err
	end
	e.status = answer.cancelled and "cancelled" or "answered"
	e.answer = answer
	e.resolved_at = now()
	resolved[id] = e.resolved_at
	if e.timer then
		pcall(vim.uv.timer_stop, e.timer)
		pcall(vim.uv.close, e.timer)
		e.timer = nil
	end
	if e.local_only then
		-- Nvim started this one: nobody is polling a file, the answer has to reach
		-- the agent's own UI or it was not delivered at all.
		local rok, rerr = respond(e)
		if not rok then
			e.status = "pending"
			e.answer = nil
			e.resolved_at = nil
			resolved[id] = nil
			notify.notify("[ask_agent.prompt] " .. tostring(rerr), vim.log.levels.WARN)
			if arm_timer then
				arm_timer(e)
			end
			return false, rerr
		end
	else
		local ok, werr = write_answer(e)
		local rok, rerr = respond(e)
		if not ok then
			notify.notify("[ask_agent.prompt] " .. (werr or "write failed"), vim.log.levels.WARN)
		end
		if not rok then
			notify.notify("[ask_agent.prompt] respond failed: " .. tostring(rerr), vim.log.levels.WARN)
		end
	end
	emit(e.status == "cancelled" and "cancelled" or "resolved", e)
	if refresh_card and not leaving then
		refresh_card(e)
	end
	return true
end

---Refuse a request on the user's behalf (or because nvim is going away).
---The agent sees `{cancelled:true}` and falls back to its own prompt.
---@param id string
---@return boolean ok, string|nil err
function M.cancel(id)
	return M.answer(id, { cancelled = true })
end

---Answer everything still pending -- called on VimLeavePre so a closing nvim
---never leaves an agent waiting for a card that no longer exists.
---@return integer cancelled
function M.cancel_all()
	leaving = true
	local n = 0
	for _, e in ipairs(order) do
		if e.status == "pending" then
			M.answer(e.id, { cancelled = true })
			n = n + 1
		end
	end
	return n
end

-- ------------------------------------------------------------------ the card

local function define_highlights()
	if HIGHLIGHTS then
		return
	end
	HIGHLIGHTS = true
	vim.api.nvim_set_hl(0, "AskAgentPromptTitle", { link = "Title", default = true })
	vim.api.nvim_set_hl(0, "AskAgentPromptKey", { link = "Special", default = true })
	vim.api.nvim_set_hl(0, "AskAgentPromptHint", { link = "Comment", default = true })
	vim.api.nvim_set_hl(0, "AskAgentPromptMeta", { link = "DiagnosticInfo", default = true })
end

---Lines for one entry, plus which line starts which option.
---@param e table
---@return string[] lines, table<integer, integer> option_line, integer hint_at, integer|nil first_option
local function render(e)
	local lines = {}
	local option_line = {}
	local title = (e.title and e.title ~= "") and e.title or "Agent needs an answer"
	local head = title
	if #order > 1 then
		local idx = 1
		for i, x in ipairs(order) do
			if x.id == e.id then
				idx = i
			end
		end
		head = string.format("%s  (%d/%d)", title, idx, #order)
	end
	lines[#lines + 1] = head
	if e.message and e.message ~= "" then
		lines[#lines + 1] = ""
		for _, l in ipairs(vim.split(e.message, "\n", { plain = true })) do
			lines[#lines + 1] = l
		end
	end
	if e.key and e.key ~= "" then
		lines[#lines + 1] = ""
		lines[#lines + 1] = "from: " .. e.key
	end
	lines[#lines + 1] = ""
	if e.method == "confirm" then
		lines[#lines + 1] = "  [y]  Allow"
		option_line[#lines] = 1
		lines[#lines + 1] = "  [n]  Block"
		option_line[#lines] = 2
	elseif e.method == "select" and e.options then
		for i, opt in ipairs(e.options) do
			lines[#lines + 1] = string.format("  [%d]  %s", i, (opt:gsub("\n", " ")))
			option_line[#lines] = i
		end
	else
		lines[#lines + 1] = "  " .. ((e.placeholder and e.placeholder ~= "") and e.placeholder or "type an answer")
	end
	lines[#lines + 1] = ""
	local hint = "1-9 pick · <CR> submit · i type · x cancel · q hide"
	lines[#lines + 1] = hint
	local first
	for line in pairs(option_line) do
		if not first or line < first then
			first = line
		end
	end
	return lines, option_line, #lines, first
end

local function close_card()
	if ui.win and vim.api.nvim_win_is_valid(ui.win) then
		pcall(vim.api.nvim_win_close, ui.win, true)
	end
	ui.win = nil
	if ui.buf and vim.api.nvim_buf_is_valid(ui.buf) then
		pcall(vim.api.nvim_buf_delete, ui.buf, { force = true })
	end
	ui.buf = nil
	ui.id = nil
end

refresh_card = function(e)
	if ui.id == e.id then
		close_card()
		M.advance(1)
	end
end

---Is the card currently showing this entry?
local function showing(id)
	return ui.win ~= nil and vim.api.nvim_win_is_valid(ui.win) and ui.id == id
end

local function submit_at_cursor()
	local e = entries[ui.id]
	if not e or e.status ~= "pending" then
		return
	end
	local _, option_line = render(e)
	local line = vim.api.nvim_win_get_cursor(ui.win)[1]
	local idx = option_line[line]
	if idx then
		if e.method == "confirm" then
			M.answer(e.id, { confirmed = idx == 1 })
		else
			M.answer(e.id, { index = idx })
		end
		return
	end
	M.input(e.id)
end

---Free-form answer through whatever input UI the user configured.
---@param id string
function M.input(id)
	local e = entries[id]
	if not e or e.status ~= "pending" then
		return
	end
	vim.ui.input({ prompt = (e.title or "Answer") .. ": ", default = e.placeholder or "" }, function(value)
		if value == nil then
			return -- aborted: keep the card, do not answer on the user's behalf
		end
		M.answer(id, { value = value })
	end)
end

---Move to the next (delta=1) or previous (delta=-1) pending request.
---@param delta integer
function M.advance(delta)
	delta = delta or 1
	local pending = {}
	for _, e in ipairs(order) do
		if e.status == "pending" then
			pending[#pending + 1] = e
		end
	end
	if #pending == 0 then
		close_card()
		return
	end
	local at = 1
	for i, e in ipairs(pending) do
		if e.id == ui.id then
			at = i
		end
	end
	if ui.id == nil then
		at = delta > 0 and 1 or #pending
	else
		at = ((at - 1 + delta) % #pending) + 1
	end
	M.open(pending[at].id)
end

---Show the card for one request (default: the oldest pending one).
---@param id string|nil
function M.open(id)
	if vim.fn.mode():match("^[iR]") then
		deferred = id
		return
	end
	deferred = nil
	define_highlights()
	local e = id and entries[id] or nil
	if not e then
		for _, x in ipairs(order) do
			if x.status == "pending" then
				e = x
				break
			end
		end
	end
	if not e then
		close_card()
		return
	end
	if showing(e.id) then
		return
	end
	close_card()
	local lines, option_line, hint_at, first_option = render(e)
	local width = 40
	for _, l in ipairs(lines) do
		width = math.max(width, vim.fn.strdisplaywidth(l))
	end
	width = math.min(width + 2, math.max(20, vim.o.columns - 8))
	local height = math.min(#lines, 20)
	local buf = vim.api.nvim_create_buf(false, true)
	vim.bo[buf].bufhidden = "hide"
	vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
	vim.bo[buf].modifiable = false
	vim.bo[buf].filetype = "markdown"
	local ns = vim.api.nvim_create_namespace("ask_agent_prompt")
	vim.api.nvim_buf_set_extmark(buf, ns, 0, 0, { end_col = #lines[1], hl_group = "AskAgentPromptTitle" })
	if e.key and e.key ~= "" then
		for i, l in ipairs(lines) do
			local s = l:find("^from: ")
			if s then
				vim.api.nvim_buf_set_extmark(buf, ns, i - 1, 0, { end_col = #l, hl_group = "AskAgentPromptMeta" })
			end
		end
	end
	for line, _ in pairs(option_line) do
		vim.api.nvim_buf_set_extmark(buf, ns, line - 1, 0, { end_col = #lines[line], hl_group = "AskAgentPromptKey" })
	end
	vim.api.nvim_buf_set_extmark(
		buf,
		ns,
		hint_at - 1,
		0,
		{ end_col = #lines[hint_at], hl_group = "AskAgentPromptHint" }
	)

	local win = vim.api.nvim_open_win(buf, true, {
		relative = "editor",
		row = math.max(1, math.floor((vim.o.lines - height) / 2) - 1),
		col = math.max(0, math.floor((vim.o.columns - width) / 2)),
		width = width,
		height = height,
		style = "minimal",
		border = "rounded",
		title = " agent asks ",
		title_pos = "center",
		zindex = 60,
	})
	vim.wo[win].wrap = true
	vim.wo[win].cursorline = true
	vim.wo[win].winhl = "Normal:NormalFloat,FloatBorder:FloatBorder"
	ui.win, ui.buf, ui.ns, ui.id = win, buf, ns, e.id

	local function map(lhs, fn, desc)
		vim.keymap.set("n", lhs, fn, { buffer = buf, nowait = true, silent = true, desc = desc })
	end
	map("<CR>", submit_at_cursor, "answer with the line under the cursor")
	map("<Esc>", close_card, "hide (the agent keeps waiting)")
	map("q", close_card, "hide (the agent keeps waiting)")
	map("i", function()
		M.input(e.id)
	end, "type a free-form answer")
	map("x", function()
		M.cancel(e.id)
	end, "cancel: the agent falls back to its own prompt")
	map("<C-n>", function()
		M.advance(1)
	end, "next pending request")
	map("<C-p>", function()
		M.advance(-1)
	end, "previous pending request")
	if e.method == "confirm" then
		map("y", function()
			M.answer(e.id, { confirmed = true })
		end, "allow")
		map("n", function()
			M.answer(e.id, { confirmed = false })
		end, "block")
	elseif e.method == "select" then
		for i in ipairs(e.options or {}) do
			if i <= 9 then
				map(tostring(i), function()
					M.answer(e.id, { index = i })
				end, "pick option " .. i)
			end
		end
	end
	vim.api.nvim_win_set_cursor(win, { first_option or math.max(1, hint_at - 2), 0 })
	emit("opened", e)
end

function M.close()
	close_card()
end

---Hide the card if it happens to show this request.
---@param id string
local function drop(id)
	if ui.id == id then
		close_card()
		M.advance(1)
	end
end

-- ------------------------------------------------------------- the request

local VALID = { select = true, confirm = true, input = true, editor = true }

---@param e table
arm_timer = function(e)
	local ms = e.timeout and (e.timeout + M.grace) or M.ttl
	local timer = vim.uv.new_timer()
	e.timer = timer
	timer:start(
		ms,
		0,
		vim.schedule_wrap(function()
			if e.status ~= "pending" then
				return
			end
			-- The agent already resolved this with its own default; writing an
			-- answer now would only race it.
			e.status = "expired"
			e.timer = nil
			pcall(vim.uv.close, timer)
			resolved[e.id] = now()
			emit("expired", e)
			drop(e.id)
		end)
	)
end

---Register a request from an agent. Idempotent by `id`: a retry (socket
---reconnect, extension reload) gets the current status instead of a second card.
---@param req table
---@return table
function M.request(req)
	M.ensure()
	if type(req.method) ~= "string" or not VALID[req.method] then
		local method = (type(req.options) == "table" and "select") or "input"
		if req.method ~= nil then
			return { ok = false, action = "prompt", error = "unknown method: " .. tostring(req.method) }
		end
		req.method = method
	end
	if req.method == "select" and (type(req.options) ~= "table" or #req.options == 0) then
		return { ok = false, action = "prompt", error = "select needs options" }
	end
	local id = (type(req.id) == "string" and req.id ~= "") and req.id or uid()
	local known = entries[id]
	if known then
		return { ok = true, action = "prompt", id = id, status = known.status, answer = known.answer }
	end
	local e = {
		id = id,
		key = type(req.key) == "string" and req.key or nil,
		method = req.method,
		title = type(req.title) == "string" and req.title or "",
		message = type(req.message) == "string" and req.message or nil,
		options = type(req.options) == "table" and req.options or nil,
		placeholder = type(req.placeholder) == "string" and req.placeholder or nil,
		timeout = tonumber(req.timeout) or nil,
		created_at = now(),
		status = "pending",
	}
	entries[id] = e
	order[#order + 1] = e
	arm_timer(e)
	emit("pending", e)
	if M.auto_open then
		pcall(M.open, id)
	end
	return { ok = true, action = "prompt", id = id, status = "pending" }
end

---Pending requests (all, or only those for one agent key).
---@param key string|nil
---@return table
function M.pending(key)
	local out, n = {}, 0
	for _, e in ipairs(order) do
		if e.status == "pending" then
			n = n + 1
			if key == nil or e.key == key then
				out[#out + 1] = e
			end
		end
	end
	return #out > 0 and out or {}, n
end

---How many requests are still waiting (all, or for one key). Cheap enough for a
---notification path: it is called once per state change, not per poll.
---@param key string|nil
---@return integer
function M.count(key)
	local n = 0
	for _, e in ipairs(order) do
		if e.status == "pending" and (key == nil or e.key == key) then
			n = n + 1
		end
	end
	return n
end

---@param id string
---@return table|nil
function M.get(id)
	return entries[id]
end

---Answer an agent that asked in its own UI (herdr/tmux pane) instead of over the
---bridge. No answer file: `respond` types it into the agent's terminal, which is
---the only delivery that means anything there.
---@param key string agent record key (`<backend>:<id>`)
---@param opts { title?: string, message?: string, method?: string, options?: string[] }|nil
---@return table|nil entry, string|nil err
function M.compose(key, opts)
	M.ensure()
	opts = opts or {}
	local state = require("ask_agent.state")
	local backends = require("ask_agent.backends")
	local ok, mod, target = pcall(function()
		local rec = state.get(key)
		if not rec then
			return nil, nil
		end
		local _, t = state.resolve(rec)
		return backends.get(rec.backend), t
	end)
	if not ok or not mod or type(mod.respond) ~= "function" or not target then
		return nil, "this agent cannot take an answer from Neovim"
	end
	local rec = state.get(key)
	local method = opts.method or ((rec.kind == "permission" or rec.kind == "auth") and "confirm" or "input")
	local id = "nvim-" .. uid()
	local e = {
		id = id,
		key = key,
		method = method,
		title = opts.title or ("Reply to " .. state.name(rec)),
		message = opts.message or rec.msg,
		options = opts.options,
		created_at = now(),
		status = "pending",
		local_only = true,
	}
	entries[id] = e
	order[#order + 1] = e
	arm_timer(e)
	emit("pending", e)
	if M.auto_open then
		pcall(M.open, id)
	end
	return e
end

---Show the oldest pending request for one agent (a card that arrived over the
---bridge). Returns false when that agent is not asking anything structured.
---@param key string
---@return boolean
function M.open_for(key)
	for _, e in ipairs(order) do
		if e.status == "pending" and e.key == key then
			M.open(e.id)
			return true
		end
	end
	return false
end

---Answer whichever blocked agent needs you most: its card if it asked over the
---bridge, otherwise a card that types the answer into its own UI. `text` answers
---immediately; without it the card is shown.
---@param text string|nil
---@return boolean ok, string|nil err
function M.reply_nearest(text)
	local state = require("ask_agent.state")
	for _, rec in ipairs(state.all({ state = "blocked" })) do
		local e
		for _, x in ipairs(order) do
			if x.status == "pending" and x.key == rec.key then
				e = x
				break
			end
		end
		if not e then
			e = M.compose(rec.key)
		end
		if e then
			if text and text ~= "" then
				return M.answer(e.id, { value = text })
			end
			M.open(e.id)
			return true
		end
	end
	return false, "no blocked agent can take an answer from Neovim"
end

---Forget resolved entries and drop answer files nobody can be waiting for.
---@param keep_s integer|nil
function M.prune(keep_s)
	keep_s = keep_s or 3600
	local cutoff = now() - keep_s * 1000
	local kept = {}
	for _, e in ipairs(order) do
		if e.status == "pending" or (e.created_at and e.created_at > cutoff) then
			kept[#kept + 1] = e
		else
			entries[e.id] = nil
			resolved[e.id] = nil
		end
	end
	order = kept
	pcall(function()
		for name, kind in vim.fs.dir(M.dir) do
			if kind == "file" and name:match("%.json$") then
				local f = M.dir .. "/" .. name
				local st = vim.uv.fs_stat(f)
				if st and (os.time() - st.mtime) > keep_s then
					pcall(os.remove, f)
				end
			end
		end
	end)
end

---One-time loop wiring. Safe to call many times.
function M.setup(opts)
	opts = opts or {}
	if type(opts.dir) == "string" and opts.dir ~= "" then
		M.dir = opts.dir:gsub("/+$", "")
	end
	if opts.auto_open ~= nil then
		M.auto_open = opts.auto_open
	end
	if tonumber(opts.ttl) then
		M.ttl = tonumber(opts.ttl)
	end
	if tonumber(opts.grace) then
		M.grace = tonumber(opts.grace)
	end
	M.ensure()
end

---Create the autocmds and the command exactly once.
function M.ensure()
	if ensured then
		return
	end
	ensured = true
	pcall(vim.fn.mkdir, M.dir, "p")
	local grp = vim.api.nvim_create_augroup("AskAgentPrompt", { clear = true })
	vim.api.nvim_create_autocmd("VimLeavePre", {
		group = grp,
		callback = function()
			M.cancel_all()
		end,
	})
	vim.api.nvim_create_autocmd("InsertLeave", {
		group = grp,
		callback = function()
			local id = deferred
			deferred = nil
			if id and M.auto_open then
				local e = entries[id]
				if e and e.status == "pending" then
					M.open(id)
				end
			end
		end,
	})
	pcall(vim.api.nvim_create_user_command, "AskAgentAnswer", function(args)
		local pending = M.pending()
		if args.args ~= "" then
			local e = pending[1]
			if e then
				return M.answer(e.id, { value = args.args })
			end
		end
		if args.args == "" and #pending == 0 then
			local ok = M.reply_nearest()
			if not ok then
				notify.notify("nothing is waiting for an answer", vim.log.levels.WARN)
			end
			return
		end
		if args.args ~= "" then
			local ok, err = M.reply_nearest(args.args)
			if not ok then
				notify.notify(err or "nothing is waiting for an answer", vim.log.levels.WARN)
			end
			return
		end
		M.open(nil)
	end, { nargs = "?", desc = "Answer the agent's pending question" })
	M.prune()
end

return M
