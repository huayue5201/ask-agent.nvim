-- lua/ask_agent/changes.lua
---@brief What an agent has changed so far, while it is still working.
--
-- The review view (`v`) answers "what did it do"; this answers "what is it doing",
-- which is the question you have for the twenty minutes in between. The source of
-- truth is the same as the review's: two trees, `snapshot`'s turn-start tree and a
-- fresh snapshot of the worktree right now. Nothing is written, nothing is staged.
--
-- Two costs are worth naming:
--
-- * the worktree is swept with `git add -A` against a temporary index, which is
--   about one `git status`. It runs on the libuv loop, never with `:wait()`, one
--   sweep at a time per agent, and a sweep that finished after a newer one started
--   is dropped instead of applied (a diff must never go backwards).
-- * file signs are only painted in buffers that match the worktree exactly. A
--   modified buffer has moved lines, so it gets no signs at all — showing stale
--   positions would be worse than showing nothing.
--
-- Signs are placed from `git diff -U0`, i.e. one mark per hunk, not per line: a
-- 400-line rewrite is four marks, not 400.

local git = require("ask_agent.git")
local snapshot = require("ask_agent.snapshot")

local M = {
	--- Live diff at all (nothing else works when this is false)
	enabled = true,
	--- Milliseconds between two sweeps of one agent's worktree
	interval = 4000,
	--- Paint hunk signs in the buffers you have open
	signs = true,
	--- Upper bound on marks per sweep: a runaway agent must not paint for seconds
	sign_limit = 300,
	--- Stop listing files after this many (the counts still cover all of them)
	max_files = 200,
}

local ns = vim.api.nvim_create_namespace("ask_agent_changes")
local sessions = {} -- key -> session
local listeners = {} -- event -> fn[]
local timer = nil
local TICK = 500

---@class ask_agent.ChangeFile
---@field path string repo-relative
---@field abs string absolute path in the worktree
---@field added integer
---@field removed integer
---@field hunks { start: integer, count: integer }[]

---@class ask_agent.Changes
---@field ts integer
---@field tree string
---@field root string
---@field files ask_agent.ChangeFile[]
---@field count integer
---@field added integer
---@field removed integer
---@field truncated boolean

local function on(event, fn)
	listeners[event] = listeners[event] or {}
	table.insert(listeners[event], fn)
	local list = listeners[event]
	return function()
		for i, f in ipairs(list) do
			if f == fn then
				table.remove(list, i)
				return
			end
		end
	end
end

local function emit(event, session)
	for _, fn in ipairs(listeners[event] or {}) do
		pcall(fn, session, event)
	end
end

---`git diff --numstat -z` into {path, added, removed}. Renames carry two extra
---NUL fields (old, then new); the new path is the one that exists now.
---@param out string
---@return { path: string, added: integer, removed: integer }[]
local function parse_numstat(out)
	local fields = {}
	for field in out:gmatch("([^%z]*)%z") do
		fields[#fields + 1] = field
	end
	local entries = {}
	local i = 1
	while i <= #fields do
		local added, removed, path = fields[i]:match("^(%-?%d*)\t(%-?%d*)\t(.*)$")
		if not added then
			break
		end
		if path == "" then
			path = fields[i + 2]
			i = i + 3
		else
			i = i + 1
		end
		if path and path ~= "" then
			entries[#entries + 1] = { path = path, added = tonumber(added) or 0, removed = tonumber(removed) or 0 }
		end
	end
	return entries
end

---Unquote a `+++ b/...` path. git quotes paths with spaces or non-ASCII.
---@param path string
---@return string
local function unquote(path)
	if path:sub(1, 1) ~= '"' then
		return path
	end
	local body = path:sub(2, -2)
	return (body:gsub("\\(.)", "%1"))
end

---`git diff -U0` into {path -> hunks}. `start` is the first line on the new side.
---@param out string
---@return table<string, { start: integer, count: integer }[]>
local function parse_patch(out)
	local files, cur = {}, nil
	for line in (out .. "\n"):gmatch("([^\n]*)\n") do
		local plus = line:match("^%+%+%+ b/(.*)\r?$")
		if plus then
			cur = { hunks = {} }
			files[unquote(plus)] = cur.hunks
		elseif cur and line:sub(1, 3) == "@@ " then
			local start, count = line:match("^@@ %-%d+,?%d* %+(%d+),?(%d*) @@")
			if start then
				cur.hunks[#cur.hunks + 1] = {
					start = tonumber(start),
					count = (count == nil or count == "") and 1 or tonumber(count),
				}
			end
		end
	end
	return files
end

---@param session table
---@param tree string
---@param numstat string
---@param patch string
---@return ask_agent.Changes
local function build(session, tree, numstat, patch)
	local hunks = parse_patch(patch)
	local data = {
		ts = vim.uv.now(),
		tree = tree,
		root = session.root,
		files = {},
		count = 0,
		added = 0,
		removed = 0,
		truncated = false,
	}
	for _, entry in ipairs(parse_numstat(numstat)) do
		data.added = data.added + entry.added
		data.removed = data.removed + entry.removed
		data.count = data.count + 1
		if #data.files < M.max_files then
			data.files[#data.files + 1] = {
				path = entry.path,
				abs = vim.fs.normalize(vim.fs.joinpath(session.root, entry.path)),
				added = entry.added,
				removed = entry.removed,
				hunks = hunks[entry.path] or {},
			}
		else
			data.truncated = true
		end
	end
	return data
end

local function clear_marks(session)
	for buf in pairs(session.painted or {}) do
		if vim.api.nvim_buf_is_valid(buf) then
			vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
		end
	end
	session.painted = {}
end

---The buffer showing this file, following symlinks (macOS temp dirs are /private/var).
---@param path string
---@return integer bufnr, 0 when nothing shows it
local function buf_of(path)
	local buf = vim.fn.bufnr(path)
	if buf > 0 then
		return buf
	end
	local real = vim.uv.fs_realpath(path)
	if real and real ~= path then
		buf = vim.fn.bufnr(real)
		if buf > 0 then
			return buf
		end
	end
	return 0
end

---@param session table
local function paint(session)
	clear_marks(session)
	if not M.signs or not session.data then
		return
	end
	local left = M.sign_limit
	for _, file in ipairs(session.data.files) do
		if left <= 0 then
			break
		end
		if #file.hunks > 0 then
			local buf = buf_of(file.abs)
			local ok = buf > 0
				and vim.api.nvim_buf_is_loaded(buf)
				and vim.bo[buf].buftype == ""
				-- a modified buffer no longer matches the worktree: line numbers would lie
				and not vim.bo[buf].modified
			if ok then
				local lines = vim.api.nvim_buf_line_count(buf)
				local painted = false
				for _, hunk in ipairs(file.hunks) do
					if left <= 0 then
						break
					end
					local row = hunk.count > 0 and (hunk.start - 1) or math.max(hunk.start - 2, 0)
					row = math.min(math.max(row, 0), math.max(lines - 1, 0))
					local added = vim.api.nvim_buf_set_extmark(buf, ns, row, 0, {
						sign_text = hunk.count > 0 and "+" or "−",
						sign_hl_group = hunk.count > 0 and "AskAgentChangeAdd" or "AskAgentChangeDelete",
						priority = 20,
					})
					if added then
						painted = true
						left = left - 1
					end
				end
				if painted then
					session.painted[buf] = true
				end
			end
		end
	end
end

---@param session table
local function refresh(session)
	if not session.start then
		return
	end
	session.gen = session.gen + 1
	local gen = session.gen
	session.busy = true
	local function done()
		session.busy = false
		session.next_at = vim.uv.now() + M.interval
	end
	git.snapshot_async(session.cwd, function(tree, err)
		if gen ~= session.gen then
			return done()
		end
		if not tree then
			session.error = err
			done()
			emit("error", session)
			return
		end
		local numstat, patch, pending = nil, nil, 2
		local function join()
			pending = pending - 1
			if pending > 0 then
				return
			end
			if gen ~= session.gen then
				return done()
			end
			session.error = nil
			session.data = build(session, tree, numstat or "", patch or "")
			done()
			paint(session)
			emit("update", session)
		end
		git.git_async(
			session.root,
			{ "diff", "--numstat", "-z", "-M", session.start, tree, "--" },
			nil,
			function(ok, out)
				if ok then
					numstat = out
				end
				join()
			end
		)
		git.git_async(
			session.root,
			{ "diff", "-U0", "--no-color", "-M", session.start, tree, "--" },
			nil,
			function(ok, out)
				if ok then
					patch = out
				end
				join()
			end
		)
	end)
end

local function tick()
	local live = false
	local now = vim.uv.now()
	for _, session in pairs(sessions) do
		live = true
		if not session.busy and now >= (session.next_at or 0) then
			session.next_at = now + M.interval
			refresh(session)
		end
	end
	if not live and timer then
		timer:stop()
	end
end

local function ensure_timer()
	if not M.enabled then
		return
	end
	if timer then
		timer:start(TICK, TICK, vim.schedule_wrap(tick))
		return
	end
	timer = vim.uv.new_timer()
	if not timer then
		return
	end
	timer:start(TICK, TICK, vim.schedule_wrap(tick))
end

---Start following one agent. The baseline is its turn-start tree when `snapshot`
---already opened one (the normal case: we sent the question), else the worktree now.
---@param backend string
---@param agent any
---@param cwd string|nil
---@return table|nil session, string|nil why
function M.watch(backend, agent, cwd)
	if not M.enabled then
		return nil, "live changes are disabled"
	end
	local key = ("%s:%s"):format(tostring(backend), tostring(agent))
	local session = sessions[key]
	if session then
		return session
	end
	cwd = cwd or vim.fn.getcwd()
	local root = git.root(cwd)
	if not root then
		return nil, "not a git repository"
	end
	local turn = snapshot.open_for(backend, agent)
	local start = turn and turn.start
	if not start then
		local ok, tree, err = pcall(git.snapshot, cwd)
		if not ok then
			return nil, tostring(tree)
		end
		if not tree then
			return nil, err
		end
		start = tree
	end
	session = {
		key = key,
		backend = backend,
		agent = agent,
		cwd = cwd,
		root = root,
		start = start,
		gen = 0,
		painted = {},
		next_at = 0,
	}
	sessions[key] = session
	ensure_timer()
	return session
end

---Stop following an agent and take its marks away. The last data is kept (callers
---that want "what it changed this turn" ask `snapshot` instead).
---@param key string
---@return boolean
function M.unwatch(key)
	local session = sessions[key]
	if not session then
		return false
	end
	session.gen = session.gen + 1 -- anything in flight is now stale
	clear_marks(session)
	sessions[key] = nil
	return true
end

---Forget every session (tests, or after a `:cd`).
function M.clear()
	for key in pairs(sessions) do
		M.unwatch(key)
	end
end

---@param key string
---@return ask_agent.Changes|nil
function M.get(key)
	local session = sessions[key]
	return session and session.data or nil
end

---@return table[] sessions
function M.list()
	local out = {}
	for _, session in pairs(sessions) do
		out[#out + 1] = session
	end
	table.sort(out, function(a, b)
		return a.key < b.key
	end)
	return out
end

---Force one sweep now (tests, or `:AskAgentChanges refresh`).
---@param key string
function M.refresh(key)
	local session = sessions[key]
	if session then
		session.next_at = 0
		if not session.busy then
			refresh(session)
		end
	end
end

---@param n integer
---@return string
local function compact(n)
	if n >= 1000 then
		return ("%.1fk"):format(n / 1000)
	end
	return tostring(n)
end

---"3f +124 −31" for one agent, "" when it changed nothing yet.
---@param key string
---@return string
function M.text(key)
	local data = M.get(key)
	if not data or data.count == 0 then
		return ""
	end
	local parts = { ("%df"):format(data.count) }
	if data.added > 0 then
		parts[#parts + 1] = "+" .. compact(data.added)
	end
	if data.removed > 0 then
		parts[#parts + 1] = "−" .. compact(data.removed)
	end
	return table.concat(parts, " ")
end

---The busiest agent's live summary, for a statusline component.
---With `key`, that agent's summary ("" when it is not being followed).
---@param opts? { key?: string, icon?: string }
---@return string
function M.statusline(opts)
	opts = opts or {}
	if opts.key then
		local text = M.text(opts.key)
		if text == "" then
			return ""
		end
		return (opts.icon or "🤖") .. " " .. text
	end
	local best, score = nil, 0
	for _, session in pairs(sessions) do
		local data = session.data
		if data and data.count > 0 then
			local s = data.added + data.removed
			if s > score then
				best, score = session, s
			end
		end
	end
	if not best then
		return ""
	end
	return (opts.icon or "🤖") .. " " .. M.text(best.key)
end

---Subscribe: "update" (a sweep landed) / "error" (the sweep failed).
---@param event "update"|"error"
---@param fn fun(session: table, event: string)
---@return fun() unsubscribe
function M.on(event, fn)
	return on(event, fn)
end

---@param key string
---@return { path: string, added: integer, removed: integer, hunks: integer }[]
function M.files(key)
	local data = M.get(key)
	local out = {}
	for _, file in ipairs((data and data.files) or {}) do
		out[#out + 1] = {
			path = file.path,
			added = file.added,
			removed = file.removed,
			hunks = #file.hunks,
		}
	end
	return out
end

---Follow the state layer: working agents get a baseline, finished ones are dropped.
---@param state table ask_agent.state
function M.attach(state)
	state.on("state", function(rec, prev)
		if not M.enabled then
			return
		end
		local cwd = rec.target and rec.target.cwd
		if rec.state == "working" then
			if prev ~= "working" then
				M.watch(rec.backend, rec.id, cwd)
			end
			return
		end
		if rec.state == "blocked" then
			-- it stopped to ask; whatever it wrote stays worth showing, and the sweep
			-- is cheap enough to keep running while you read the question
			M.watch(rec.backend, rec.id, cwd)
			return
		end
		M.unwatch(rec.key)
	end)
end

function M.setup(opts)
	opts = opts or {}
	for _, key in ipairs({ "enabled", "interval", "signs", "sign_limit", "max_files" }) do
		if opts[key] ~= nil then
			M[key] = opts[key]
		end
	end
	vim.api.nvim_set_hl(0, "AskAgentChangeAdd", { link = "DiffAdd", default = true })
	vim.api.nvim_set_hl(0, "AskAgentChangeDelete", { link = "DiffDelete", default = true })
	if not M.enabled then
		M.clear()
	elseif next(sessions) then
		ensure_timer()
	end
	M.ensure()
end

---Repaint every followed agent: a buffer that was opened (or saved) after a sweep has
---no marks yet, and the sweeps are seconds apart, so waiting for the next one is visible.
local function repaint()
	if not M.signs then
		return
	end
	for _, session in ipairs(M.list()) do
		paint(session)
	end
end

---`:AskAgentChanges [on|off|refresh]` — the signs are the part people turn off.
function M.ensure()
	if M._ensured then
		return
	end
	M._ensured = true
	pcall(M.setup)
	local group = vim.api.nvim_create_augroup("AskAgentChanges", { clear = true })
	vim.api.nvim_create_user_command("AskAgentChanges", function(cmd)
		local what = cmd.args ~= "" and cmd.args or "refresh"
		if what == "on" or what == "off" then
			M.signs = what == "on"
			for _, session in ipairs(M.list()) do
				paint(session)
			end
			return
		end
		for _, session in ipairs(M.list()) do
			M.refresh(session.key)
		end
		local live = M.statusline()
		vim.notify(live ~= "" and ("ask-agent: " .. live) or "ask-agent: nothing changed yet")
	end, {
		nargs = "?",
		complete = function()
			return { "on", "off", "refresh" }
		end,
		desc = "ask-agent: what the working agents have changed so far",
	})
	vim.api.nvim_create_autocmd("ColorScheme", {
		group = group,
		callback = function()
			pcall(M.setup, {})
		end,
	})
	-- Opened late, or saved back into sync: the marks belong to the buffer, not to the sweep
	vim.api.nvim_create_autocmd({ "BufReadPost", "BufWinEnter", "BufWritePost" }, {
		group = group,
		callback = repaint,
	})
end

return M
