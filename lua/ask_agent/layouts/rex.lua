-- lua/ask_agent/layouts/rex.lua
---@brief Layout adapter for rex (terminal multiplexer): reads its pane geometry so
---agent instances can be mapped onto concrete cells in the terminal.
--
-- Data source: `rex session inspect <session> --json` (~30ms in practice), whose
-- core structure is
--   { label, active_window_id, windows = { { window_id, layers = { { kind = "tiled",
--     layout = <node>, blocks = { ... } } } } }, blocks = { { block_id, label } } }
--   <node> = { block_id, rect = {x, y, w, h} }              -- leaf: 0..1 normalised
--          | { split = { direction, ratio, before, after } } -- branch
--
-- When the nvim process itself lives in rex it gets REX_SESSION / REX_BLOCK in
-- its environment; that locates "the window I am looking at", and flattening
-- that window's leaves gives the map data.
local M = { id = "rex", label = "rex" }

local CACHE_MS = 1500
local cache = {}

local function env(name)
	local v = vim.env[name]
	if type(v) ~= "string" or v == "" then
		return nil
	end
	return v
end

---The rex session that holds a block.
--
-- `$REX_SESSION` is set when rex starts the shell itself. An embedded editor (a client
-- starting `nvim --embed` in a block) or a nested nvim often inherits only
-- `$REX_BLOCK`, and without a session the map has nothing to draw — it silently fell
-- back to the list. The block knows its session, so ask it (once per block). Agent
-- targets hand us the same pair from their registry entry, with the session often
-- absent for the same reason.
---@type table<string, string>
local block_sessions = {}

---@param block string|nil
---@return string|nil
function M.session_of(block)
	if type(block) ~= "string" or block == "" then
		return nil
	end
	local hit = block_sessions[block]
	if hit then
		return hit
	end
	local cli = require("ask_agent.rex_cli").path()
	if not cli then
		return nil
	end
	local ok, res = pcall(function()
		return vim.system({ cli, "block", "inspect", block, "--json" }, { text = true }):wait(2000)
	end)
	if not ok or not res or res.code ~= 0 then
		return nil
	end
	local decoded, data = pcall(vim.json.decode, res.stdout)
	local id = decoded and type(data) == "table" and data.session_id or nil
	if type(id) ~= "string" or id == "" then
		return nil
	end
	block_sessions[block] = id
	return id
end

---The rex session this nvim lives in.
---@return string|nil
function M.session()
	return env("REX_SESSION") or M.session_of(env("REX_BLOCK"))
end

function M.block()
	return env("REX_BLOCK")
end

---Whether the map is usable at all: inside rex and the rex command is available.
function M.available()
	return M.session() ~= nil and require("ask_agent.rex_cli").available()
end

---Get the inspect result for a session (short cache so one picker session does
---not spawn the process over and over).
---@param session string|nil
---@return table|nil data, string|nil err
function M.inspect(session)
	session = session or M.session()
	if not session then
		return nil, "not inside rex (no REX_SESSION)"
	end
	local now = vim.uv.now()
	local hit = cache[session]
	if hit and now - hit.ts < CACHE_MS then
		return hit.data
	end
	local ok, res = pcall(function()
		return vim.system(
			{ require("ask_agent.rex_cli").path() or "rex", "session", "inspect", session, "--json" },
			{ text = true }
		):wait(2000)
	end)
	if not ok or not res or res.code ~= 0 then
		return nil, "rex session inspect failed"
	end
	local decoded, data = pcall(vim.json.decode, res.stdout)
	if not decoded or type(data) ~= "table" then
		return nil, "cannot parse rex output"
	end
	cache[session] = { ts = now, data = data }
	return data
end

local function flatten(node, out)
	if type(node) ~= "table" then
		return
	end
	if node.block_id then
		if node.rect then
			table.insert(out, { block_id = node.block_id, rect = node.rect })
		end
		return
	end
	local split = node.split
	if type(split) ~= "table" then
		return
	end
	flatten(split.before, out)
	flatten(split.after, out)
end

---Flatten every layer of a window -> { { id, block_id, rect, kind }, ... }
--
-- Array order is stacking order: the tiled layer is at the bottom, floating
-- layers stack upwards in array order (later entries are on top, matching rex's
-- raise_layer/lower_layer order). `rect` is already absolute within the whole
-- window (floating layers write their bounds into it), so the layers can simply
-- be painted over each other.
---@param window table
---@return table[]
function M.panes(window)
	local out = {}
	for _, layer in ipairs((window or {}).layers or {}) do
		local kind = layer.kind or "tiled"
		if layer.layout then
			local layer_panes = {}
			flatten(layer.layout, layer_panes)
			for _, p in ipairs(layer_panes) do
				p.kind = kind
				p.id = p.block_id
				table.insert(out, p)
			end
		end
	end
	return out
end

---Pane id nvim is focused on (the "cursor" of the map).
---@return string|nil
function M.cursor()
	return M.block()
end

---Panes of a window, always from the full split tree.
--
-- Rex zoom (`rex zoom`) only changes what is drawn; the window still reports its
-- full split tree. The map needs that tree: agents often live in a pane that is
-- hidden by zoom, and collapsing to the zoomed pane made them unplaceable (the
-- picker then fell back to the list). Keep every pane so the map stays useful.
---@param window table
---@return table[]
function M.visible_panes(window)
	return M.panes(window)
end

---Which pane hosts a given agent instance: the rex locator is stamped onto the
---target by the backend (`target.rex = { session, block }`).
---@param t table
---@return string|nil
function M.match(t)
	local loc = t and t.rex
	return type(loc) == "table" and loc.block or nil
end

-- Pids a block's terminal runs, cached briefly: `block call ... process` spawns a CLI
-- and the map asks once per candidate without a rex locator.
local pid_cache = {}
local PID_MS = 4000

---@param session string
---@param block string
---@return table<integer, boolean>|nil
local function block_pids(session, block)
	local hit = pid_cache[block]
	if hit and vim.uv.now() - hit.ts < PID_MS then
		return hit.pids
	end
	local cli = require("ask_agent.rex_cli").path()
	if not cli then
		return nil
	end
	local ok, res = pcall(function()
		return vim.system({ cli, "block", "call", "-s", session, "-b", block, "process" }, { text = true }):wait(2000)
	end)
	if not ok or not res or res.code ~= 0 then
		return nil
	end
	local decoded, data = pcall(vim.json.decode, res.stdout)
	if not decoded or type(data) ~= "table" then
		return nil
	end
	local pids = {}
	-- name the slots instead of listing them: `{ nil, child }` is a hole and ipairs
	-- stops right there
	for _, key in ipairs({ "foreground", "child" }) do
		local slot = data[key]
		if type(slot) == "table" and tonumber(slot.pid) then
			pids[tonumber(slot.pid)] = true
		end
	end
	for _, a in ipairs(data.ancestors or {}) do
		if tonumber(a.pid) then
			pids[tonumber(a.pid)] = true
		end
	end
	pid_cache[block] = { ts = vim.uv.now(), pids = pids }
	return pids
end

---Which pane runs a given process, for a target that never learnt its block.
--
-- An agent registers `{ session, block }` when it starts inside rex, but a pi (or any
-- TUI) started before that field existed, or started in a way that loses `$REX_BLOCK`,
-- only has a pid. Rex reports each block's foreground process and its ancestors, and a
-- TUI is one of those, so the pid is enough to place it.
---@param pid integer|string
---@param data table|nil the `session inspect` result, when the caller already has it
---@return string|nil block
function M.by_pid(pid, data)
	pid = tonumber(pid)
	if not pid then
		return nil
	end
	local session = M.session()
	if not session then
		return nil
	end
	if not data then
		local ok, got = pcall(M.inspect, session)
		if not ok or type(got) ~= "table" then
			return nil
		end
		data = got
	end
	for _, w in ipairs(data.windows or {}) do
		for _, p in ipairs(M.panes(w)) do
			local pids = block_pids(session, p.id)
			if pids and pids[pid] then
				return p.id
			end
		end
	end
	return nil
end

---Adapter contract: the window nvim lives in (falls back to the active window).
---@param session string|nil
---@return table|nil window, table|nil data, string|nil err
function M.window(session)
	return M.current_window(session)
end

---The window nvim itself lives in (falls back to the active window).
---@param session string|nil
---@return table|nil window, table|nil data, string|nil err
function M.current_window(session)
	local data, err = M.inspect(session)
	if not data then
		return nil, nil, err
	end
	local want = M.block()
	if want then
		for _, w in ipairs(data.windows or {}) do
			for _, p in ipairs(M.panes(w)) do
				if p.block_id == want then
					return w, data
				end
			end
		end
	end
	for _, w in ipairs(data.windows or {}) do
		if w.window_id == data.active_window_id then
			return w, data
		end
	end
	return (data.windows or {})[1], data
end

---Every window of the session, in the order rex reports them.
--
-- One `session inspect` already returns all windows, so the map can offer tabs without a
-- second call: switching tabs only changes which window's panes are drawn.
-- Unnamed windows are auto-labelled "Window ec7db867" by rex; that is noise on a strip one
-- cell tall, so those come back with `label = nil` and the map shows the tab number instead.
---@param data? table inspect result (fetched when omitted)
---@return table[] { { id, label?, panes, cursor?, active } }
function M.windows(data)
	data = data or select(1, M.inspect())
	local out = {}
	for i, w in ipairs((data or {}).windows or {}) do
		local label = w.label
		if type(label) ~= "string" or label == "" or label:match("^Window %x+$") then
			label = nil
		end
		table.insert(out, {
			id = w.window_id or ("window-" .. i),
			label = label,
			panes = M.panes(w),
			cursor = w.focused_block_id,
			active = w.window_id == (data or {}).active_window_id,
		})
	end
	return out
end

require("ask_agent.layouts").register(M)

return M
