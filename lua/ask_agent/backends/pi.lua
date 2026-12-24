-- lua/ask_agent/backends/pi.lua
---@brief pi backend: writes one line of JSON to the unix socket of a pi instance
---running in a terminal.
--
-- Contract (pi side: extensions/nvim-context.ts):
--   ~/.cache/pi-agent/ask/<pid>.sock   unix socket, receives one JSON line
--                                       {"text": "...", "task_id": "...", "anchor": {...}}
--     `task_id` is optional and opaque: the extension quotes it back with the
--     final answer (`action=result` over the nvim bridge), so the question and
--     the answer can be paired without parsing a transcript.
--   ~/.cache/pi-agent/ask/<pid>.json   registry {pid, sock, cwd, ts, embedded, busy, waiting}
--     `busy` is rewritten by the extension on agent_start/agent_settled, so nvim can
--     tell "idle" from "processing a task"; messages sent while busy are queued by pi
--     as follow-ups instead of interrupting the current tool chain.
--     `waiting = {kind, title, since}` appears while a blocking `ctx.ui` dialog is
--     open (pi's own picker, another extension, the project-trust prompt). That is
--     the only way to tell "the agent asks you to pick a plan" from "it is running
--     a tool": both look like busy from the outside.
-- `embedded=true` means this pi runs as `pi --mode rpc` (started and owned by an
-- ACP client such as codecompanion): messages sent to it only go back to that
-- client, never to nvim. Such instances are excluded from cwd matching by
-- default (see `avoid` in backends/init.lua).
-- `anchor` is optional and structured (see context.capture): the extension renders the
-- <nvim-context> block itself (renderBlock in nvim-context.ts), so `text` stays the
-- question as it was typed. Older extensions ignore the field, which is why the text
-- still carries the same block when `anchor` is absent.
-- pi only has to sendUserMessage the assembled message into its own session.

local M = { id = "pi", label = "pi" }
local notify = require("ask_agent.notify")

-- The icon is not hardcoded here: pickers and notifications resolve it from the
-- backend id / instance id in ask_agent/icons.lua (pi = π), and it can be
-- overridden via ai.setup({ icons = { pi = ... } }).

local function ask_dir()
	local cache = os.getenv("XDG_CACHE_HOME") or (os.getenv("HOME") .. "/.cache")
	return cache .. "/pi-agent/ask"
end

---Is the pid still alive? uv.kill(pid, 0) only probes, returning true means
---alive; EPERM means the process exists but we may not signal it, which also
---counts as alive.
---@param pid integer|nil
---@return boolean
local function alive(pid)
	if not pid or pid <= 0 then
		return false
	end
	local ok, res, err_name = pcall(vim.uv.kill, pid, 0)
	if ok and res then
		return true
	end
	return ok and err_name == "EPERM"
end

---Where a pid runs, for an instance whose registry cannot say: Linux keeps the cwd in
-- /proc, elsewhere this is nil and the instance simply sorts as another project.
---@param pid integer
---@return string|nil
local function cwd_of(pid)
	local ok, path = pcall(vim.uv.fs_readlink, "/proc/" .. pid .. "/cwd")
	if ok and type(path) == "string" and path ~= "" then
		return path
	end
	return nil
end

---pi's `UIPromptKind` mapped onto the state layer's blocked kinds: only `confirm`
---gates a destructive action, the rest are questions the agent needs answered.
local WAITING_KINDS = {
	confirm = "permission",
	select = "question",
	input = "question",
	editor = "question",
	custom = "question",
}

---Normalise the registry's `waiting` field; nil when no dialog is open.
---@param entry table
---@return { kind: string, raw_kind: string, title: string|nil, since: integer|nil }|nil
local function waiting_of(entry)
	local w = entry.waiting
	if type(w) ~= "table" then
		return nil
	end
	local raw = type(w.kind) == "string" and w.kind or "custom"
	return {
		kind = WAITING_KINDS[raw] or "question",
		raw_kind = raw,
		title = type(w.title) == "string" and w.title ~= "" and w.title or nil,
		since = tonumber(w.since),
	}
end

---Normalise the usage/model fields the extension writes to the registry into the
---shape views know: `{ model?, provider?, tokens?, cost? }`.
---@param entry table|nil
---@return table|nil
local function meta_of(entry)
	if type(entry) ~= "table" then
		return nil
	end
	local meta = {}
	local model = entry.model
	local provider = entry.provider
	if type(model) == "table" then
		provider = provider or model.provider
		model = model.id and ((type(model.provider) == "string" and model.provider ~= "" and (model.provider .. "/") or "") .. model.id)
			or model.name
	end
	if type(model) == "string" and model ~= "" then
		meta.model = model
	elseif type(provider) == "string" and provider ~= "" and type(entry.model_id) == "string" then
		meta.model = provider .. "/" .. entry.model_id
	end
	if type(provider) == "string" and provider ~= "" then
		meta.provider = provider
	end
	local u = entry.usage
	if type(u) == "table" then
		local function num(...)
			for i = 1, select("#", ...) do
				local n = tonumber(select(i, ...))
				if n then
					return n
				end
			end
		end
		local input = num(u.input, u.input_tokens, u.prompt_tokens)
		local output = num(u.output, u.output_tokens, u.completion_tokens)
		local cache_read = num(u.cache_read, u.cacheRead, u.cache_read_input_tokens)
		local cache_write = num(u.cache_write, u.cacheWrite, u.cache_creation_input_tokens)
		if input or output or cache_read or cache_write then
			meta.tokens = {
				input = input or 0,
				output = output or 0,
				cache_read = cache_read or 0,
				cache_write = cache_write or 0,
			}
		end
		local cost = u.cost
		if type(cost) == "table" then
			cost = num(cost.total, cost.input, cost.output)
		end
		cost = num(cost, u.total_cost, u.cost_total)
		if cost then
			meta.cost = cost
		end
	end
	if meta.model == nil and meta.provider == nil and meta.tokens == nil and meta.cost == nil then
		return nil
	end
	return meta
end

---Read the registry directory once; split entries into live and exited instances (most recent first).
---Dead entries are kept so the picker can show "not running" instead of silently hiding them.
---@return table[] live, table[] dead
local function scan()
	local dir = ask_dir()
	local live, dead = {}, {}
	if vim.fn.isdirectory(dir) == 0 then
		return live, dead
	end
	local seen = {}
	for _, name in ipairs(vim.fn.readdir(dir) or {}) do
		if name:match("%.json$") then
			local ok, entry = pcall(function()
				return vim.json.decode(table.concat(vim.fn.readfile(dir .. "/" .. name), "\n"))
			end)
			if ok and type(entry) == "table" and entry.sock then
				seen[tostring(entry.pid)] = true
				-- Only live pids are usable (uv.kill avoids a subprocess: ~0.001ms vs
				-- ~1.9ms for vim.fn.system). Note uv.kill does not throw; its
				-- return value is the result: true when alive, nil + "ESRCH" when
				-- dead. When we may not signal the process it is nil + "EPERM"
				-- (also alive). Never use pcall's success to decide liveness --
				-- that was the old bug that kept dead instances in the list.
				local pid_alive = alive(tonumber(entry.pid))
				local embedded = entry.embedded == true
				local t = {
					id = tostring(entry.pid),
					protocol = tonumber(entry.protocol),
					-- the process itself: the map finds the pane it runs in when the
					-- registry predates the `rex` field (see layouts.rex.by_pid)
					pid = tonumber(entry.pid),
					label = ("pid %s%s"):format(entry.pid, embedded and " (acp)" or ""),
					cwd = entry.cwd,
					sock = entry.sock,
					ts = entry.ts or 0,
					embedded = embedded,
					-- When running inside rex, carry {session, block}: the map
					-- picker uses it to draw this instance in the right cell of
					-- the terminal layout (older pi versions do not write it,
					-- so it stays nil)
					rex = type(entry.rex) == "table" and entry.rex or nil,
					-- true while a turn is running: a question sent now is queued
					-- as a follow-up, not answered immediately
					busy = entry.busy == true,
					-- a blocking ctx.ui dialog is open: the agent is waiting for the
					-- user right now (surfaced as `blocked` by probe)
					waiting = waiting_of(entry),
					meta = meta_of(entry),
					avoid = embedded
							and "embedded pi (driven by codecompanion/ACP): replies only appear in that chat buffer"
						or nil,
				}
				table.insert(pid_alive and live or dead, t)
			end
		end
	end
	-- A live instance whose registry file is gone (a cleaning script, a crash between
	-- write and rename, a hand-deleted cache) is still listening, so it is still
	-- sendable: list it by pid instead of letting it vanish from the picker. Only
	-- the pid is known for certain; the rest is filled in once it writes the file
	-- again (the extension rewrites it every 30 seconds).
	for _, name in ipairs(vim.fn.readdir(dir) or {}) do
		local pid = tonumber(name:match("^(%d+)%.sock$"))
		if pid and not seen[tostring(pid)] and alive(pid) then
			seen[tostring(pid)] = true
			local st = vim.uv.fs_stat(dir .. "/" .. name)
			table.insert(live, {
				id = tostring(pid),
				pid = pid,
				label = ("pid %d"):format(pid),
				sock = dir .. "/" .. name,
				cwd = cwd_of(pid),
				ts = st and math.floor(st.mtime.sec) or 0,
				embedded = false,
				busy = false,
				registry_missing = true,
			})
		end
	end
	table.sort(live, function(a, b)
		return a.ts > b.ts
	end)
	table.sort(dead, function(a, b)
		return a.ts > b.ts
	end)
	return live, dead
end

---Live pi instances (most recent first). These are the only sendable targets.
---@return table[]
function M.targets()
	local live = scan()
	return live
end

---Registry entries whose process is gone: shown greyed out by the picker, never sent to.
---@return table[]
function M.stale_targets()
	local _, dead = scan()
	return dead
end

---Is the instance still there, and is it free? Re-checked when the picker opens, because
---an instance can exit between listing and choosing.
---@param target table
---@return { running: boolean, busy?: boolean, state?: string, kind?: string, msg?: string, detail?: string }
function M.probe(target)
	if not alive(tonumber(target.id)) then
		return { running = false, detail = "process exited" }
	end
	if target.sock and vim.uv.fs_stat(target.sock) == nil then
		return { running = false, detail = "socket missing" }
	end
	-- busy is carried by the listing; re-read the registry so a turn that started
	-- (or settled) while the picker was open is reflected
	local busy = target.busy == true
	local waiting = target.waiting
	local ok, entry = pcall(function()
		local path = ask_dir() .. "/" .. tostring(target.id) .. ".json"
		return vim.json.decode(table.concat(vim.fn.readfile(path), "\n"))
	end)
	local meta
	if ok and type(entry) == "table" then
		busy = entry.busy == true
		waiting = waiting_of(entry)
		meta = meta_of(entry)
	else
		meta = target.meta
	end
	-- An open dialog means the agent cannot continue until the user answers, so it
	-- outranks `busy`. While idle, `select`/`input` prompts are usually the user's
	-- own picker (`/model`, `/sessions`), which must not be announced as "waiting
	-- for you"; a `confirm` is reported either way because it gates the work itself
	-- (the project-trust prompt fires before the turn, while busy is still false).
	if waiting and (busy or waiting.raw_kind == "confirm") then
		return {
			running = true,
			busy = busy,
			state = "blocked",
			kind = waiting.kind,
			msg = waiting.title,
			detail = waiting.title and ("waiting: " .. waiting.title) or "waiting for input",
			meta = meta,
		}
	end
	if busy then
		return { running = true, busy = true, detail = "busy", meta = meta }
	end
	return { running = true, meta = meta }
end

function M.available()
	if #M.targets() > 0 then
		return true
	end
	return false, "no live pi (start `pi` in a terminal; the extension registers its socket automatically)"
end

--- This backend understands the anchor as a field, so `text` arrives without the
--- context block and the extension re-assembles the message (see M.anchor_payload).
M.anchor_payload = true

---@param target table
---@param text string
---@param opts { task_id?: string, anchor?: table }|nil
---@return boolean ok, string? err
function M.send(target, text, opts)
	local ok, chan = pcall(vim.fn.sockconnect, "pipe", target.sock, {
		rpc = false,
		-- Receive the ack asynchronously: warn on write failures (e.g. the
		-- instance just died) without blocking the UI
		on_data = function(_, data)
			local line = data and data[1] or ""
			if line:find('"ok":false', 1, true) then
				vim.schedule(function()
					notify.notify("[pi] send failed: " .. line, vim.log.levels.WARN)
				end)
			end
		end,
	})
	if not ok or chan == 0 then
		return false, ("cannot connect to pi socket: %s (the instance may have exited)"):format(target.sock)
	end
	local payload = {
		text = text,
		task_id = opts and opts.task_id,
		-- JSON-safe already (context.capture only stores plain values), sent as-is so the
		-- agent side can format or attach it without reparsing prose.
		anchor = opts and opts.anchor or nil,
	}
	vim.fn.chansend(chan, vim.json.encode(payload) .. "\n")
	-- keep the channel open long enough for the ack; does not block nvim
	vim.defer_fn(function()
		pcall(vim.fn.chanclose, chan)
	end, 1500)
	return true
end

return M
