-- lua/ask_agent/aliases.lua
---@brief Give agent instances a human name: "this pi is the api refactor".
--
-- A name belongs to one running instance and nothing else. It is keyed by
-- backend + instance id (plus the instance start time when the backend provides
-- one). When the process exits its name is cleared: a restart is a new agent and
-- starts unnamed. Names are never inherited through a directory slot.
--
-- The file lives in `<cache>/ask-agent/aliases.json` (override with
-- `require("ask_agent.aliases").setup({ file = "/path/to/aliases.json" })`).

local M = {}

local fn = vim.fn
local uv = vim.uv

local FILE = fn.stdpath("cache") .. "/ask-agent/aliases.json"

---@class AskAgentAliasStore
---@field version integer
---@field exact table<string, { name: string, ts?: string, cwd?: string|nil, backend?: string|nil }>

---@type AskAgentAliasStore|nil
local cache

---Override the aliases file path.
---@param opts { file?: string }|nil
function M.setup(opts)
	opts = opts or {}
	if type(opts.file) == "string" and opts.file ~= "" then
		FILE = opts.file
		cache = nil
	end
end

---Where instance names are stored.
---@return string
function M.file()
	return FILE
end

---@return AskAgentAliasStore
local function blank()
	return { version = 3, exact = {} }
end

-- A name is a label, not a paragraph: cap it by display cells so a terminal
-- title or a pasted statusline chunk cannot swallow the agent list.
local MAX_NAME = 32

---Collapse whitespace and shorten to MAX_NAME cells (ellipsis included).
---@param name string|nil
---@return string|nil
local function tidy(name)
	if type(name) ~= "string" then
		return name
	end
	name = vim.trim((name:gsub("[%c]", " ")):gsub("%s+", " "))
	if name == "" then
		return name
	end
	return require("ask_agent.text").fit(name, MAX_NAME) or name
end

---@param rec table
---@return boolean
local function valid(rec)
	return type(rec) == "table" and type(rec.name) == "string" and rec.name ~= ""
end

---Read the current format and the older exact/flat formats. Older directory
---slots are deliberately ignored: a name must not outlive its instance.
---@return AskAgentAliasStore
local function load()
	if cache then
		return cache
	end
	cache = blank()
	local file = M.file()
	if fn.filereadable(file) == 1 then
		local ok, data = pcall(vim.json.decode, table.concat(fn.readfile(file), "\n"))
		if ok and type(data) == "table" then
			if (data.version == 2 or data.version == 3) and type(data.exact) == "table" then
				for id, rec in pairs(data.exact) do
					if valid(rec) then
						cache.exact[tostring(id)] = rec
					end
				end
			else
				-- v1 stored one flat map keyed by pid; keep those names exact.
				for id, rec in pairs(data) do
					if valid(rec) then
						cache.exact[tostring(id)] = rec
					end
				end
			end
		end
	end
	return cache
end

---@return boolean
local function save()
	local ok, encoded = pcall(vim.json.encode, load())
	if not ok then
		return false
	end
	local file = M.file()
	pcall(fn.mkdir, fn.fnamemodify(file, ":h"), "p")
	local fd = io.open(file, "w")
	if not fd then
		return false
	end
	fd:write(encoded)
	fd:close()
	return true
end

---@param t table|nil
---@param backend string|nil
---@return string|nil
local function backend_of(t, backend)
	return backend or (type(t) == "table" and t.backend) or nil
end

---@param t table|nil
---@return string|nil
local function id_of(t)
	if type(t) ~= "table" or t.id == nil then
		return nil
	end
	return tostring(t.id)
end

---@param t table|nil
---@param backend string|nil
---@return string|nil
local function exact_key(t, backend)
	local id = id_of(t)
	if not id then
		return nil
	end
	local b = backend_of(t, backend)
	return b and (b .. "|" .. id) or id
end

---@param dir string|nil
---@return string|nil
local function norm_dir(dir)
	if type(dir) ~= "string" or dir == "" then
		return nil
	end
	return uv.fs_realpath(dir) or dir:gsub("/+$", "")
end

---@param t table|nil
---@return string
local function ts_of(t)
	return type(t) == "table" and t.ts ~= nil and tostring(t.ts) or ""
end

---An alias matches only the same instance id and start time (when both sides
---know one). A changed start time means a new process, even if a pid or pane id
---was reused.
---@param rec table
---@param t table
---@return boolean
local function ts_matches(rec, t)
	local stored, current = tostring(rec.ts or ""), ts_of(t)
	return stored == "" or current == "" or stored == current
end

---@param id string|nil
---@return boolean provably gone (a pid that no longer exists)
local function pid_dead(id)
	local pid = tonumber(id)
	if not pid or pid <= 0 then
		return false
	end
	local ok, res, err = pcall(uv.kill, pid, 0)
	if not ok or res ~= nil then
		return false
	end
	return type(err) == "string" and err:find("ESRCH", 1, true) ~= nil
end

---@param t table|nil target
---@param backend string|nil
---@return string|nil
function M.get(t, backend)
	local id = id_of(t)
	if not id or pid_dead(id) then
		return nil
	end
	local store = load()
	local b = backend_of(t, backend)
	local rec = store.exact[exact_key(t, backend) or id] or store.exact[id]
	if not rec then
		return nil
	end
	if rec.backend and b and rec.backend ~= b then
		return nil
	end
	if not ts_matches(rec, t) then
		return nil
	end
	return tidy(rec.name)
end

---Bind a name to this exact instance (an empty name clears it).
---@param t table target
---@param backend string|nil
---@param name string
---@return boolean ok
function M.set(t, backend, name)
	local id = id_of(t)
	if not id then
		return false
	end
	name = tidy(tostring(name or "")) or ""
	if name == "" then
		return M.clear(t, backend)
	end
	local store = load()
	local key = exact_key(t, backend)
	if not key then
		return false
	end
	store.exact[key] = { name = name, ts = ts_of(t), cwd = t.cwd, backend = backend_of(t, backend) }
	return save()
end

---Remove this instance's name.
---@param t table target
---@param backend string|nil
---@return boolean ok
function M.clear(t, backend)
	local store = load()
	local id = id_of(t)
	local key = exact_key(t, backend)
	local removed = false
	if key and store.exact[key] then
		store.exact[key] = nil
		removed = true
	end
	-- legacy v1 key (plain pid)
	if id and store.exact[id] then
		store.exact[id] = nil
		removed = true
	end
	if not removed then
		return true
	end
	return save()
end

---A readable name when nothing was stored: the directory, not the pid.
---@param t table|nil
---@return string
function M.default_name(t)
	t = type(t) == "table" and t or {}
	if type(t.title) == "string" and vim.trim(t.title) ~= "" then
		return tidy(t.title)
	end
	-- pi calls every target "pid 1234"; that is the number users cannot use.
	if type(t.label) == "string" and vim.trim(t.label) ~= "" and not t.label:match("^pid ") then
		return tidy(t.label)
	end
	local dir = norm_dir(t.cwd)
	if dir then
		local base = fn.fnamemodify(dir, ":t")
		if base ~= "" and base ~= "/" then
			return tidy(base)
		end
	end
	return tidy(t.label and tostring(t.label) or tostring(t.id or "?"))
end

---@return table
function M.all()
	return vim.deepcopy(load())
end

---Drop names whose pid is gone. Non-pid instances are cleared by the state
---layer when they disappear.
---@return integer removed entries
function M.cleanup()
	local store = load()
	local removed = 0
	for key in pairs(store.exact) do
		local id = tostring(key):match("|([^|]+)$") or tostring(key)
		if pid_dead(id) then
			store.exact[key] = nil
			removed = removed + 1
		end
	end
	if removed > 0 then
		save()
	end
	return removed
end

---Drop names for instances that no longer exist.
---@param live table<string, true> instance ids still alive
---@return integer removed
function M.prune(live)
	local store = load()
	local removed = 0
	for key in pairs(store.exact) do
		local id = tostring(key):match("|([^|]+)$") or tostring(key)
		if not live[id] then
			store.exact[key] = nil
			removed = removed + 1
		end
	end
	if removed > 0 then
		save()
	end
	return removed
end

return M
