-- lua/ask_agent/integrations.lua
---@brief Open-box companion deployment: pi extension, Claude Code hook, and
---their status for health checks. Only writes into agent directories that
---already exist (a machine without pi/Claude is left untouched), and never
---overwrites a file or symlink owned by the user.

local M = {}

---Protocol version for the nvim <-> pi extension contract (registry + socket).
---Older extensions omit the field and remain compatible; newer fields are additive.
M.PROTOCOL = 1

---@type { enabled: boolean, auto_install: boolean, pi: boolean, claude: boolean, home: string|nil }
local config = {
	enabled = true,
	auto_install = true,
	pi = true,
	claude = true,
	home = nil,
}

---@type { id: string, label: string, state: string, path: string, detail?: string }[]
local statuses = {}

local function plugin_root()
	local src = debug.getinfo(1, "S").source:sub(2)
	return vim.fs.normalize(vim.fn.fnamemodify(src, ":p:h:h:h"))
end

local function home_dir()
	local home = config.home or vim.env.HOME
	if not home or home == "" then
		home = vim.fn.expand("~")
	end
	return vim.fs.normalize(home)
end

local function exists(path)
	return vim.uv.fs_lstat(path) ~= nil
end

local function is_dir(path)
	local st = vim.uv.fs_stat(path)
	return st ~= nil and st.type == "directory"
end

local function real(path)
	return vim.uv.fs_realpath(path)
end

local function read_file(path)
	local f = io.open(path, "rb")
	if not f then
		return nil
	end
	local content = f:read("*a")
	f:close()
	return content
end

local function write_file(path, content)
	local dir = vim.fn.fnamemodify(path, ":h")
	if dir ~= "" and not is_dir(dir) then
		vim.fn.mkdir(dir, "p")
	end
	local tmp = ("%s.ask-agent-tmp-%d"):format(path, vim.uv.os_getpid())
	local ok = vim.fn.writefile({ content }, tmp, "b")
	if ok ~= 0 then
		os.remove(tmp)
		return false, "write failed"
	end
	local st = vim.uv.fs_stat(path)
	local renamed, err = vim.uv.fs_rename(tmp, path)
	if not renamed then
		os.remove(tmp)
		return false, err or "rename failed"
	end
	if st and st.mode then
		pcall(vim.uv.fs_chmod, path, bit.band(st.mode, 511))
	end
	return true
end

---Compare an existing destination to our source. Returns "ok" (already ours),
---or a conflict description. Missing destination returns nil.
local function existing_state(src, dest)
	local st = vim.uv.fs_lstat(dest)
	if not st then
		return nil
	end
	local target = real(dest)
	if target and target == (real(src) or src) then
		return "ok"
	end
	if st.type == "file" then
		local a, b = read_file(src), read_file(dest)
		if a ~= nil and a == b then
			return "ok"
		end
	elseif st.type == "link" then
		local link = vim.uv.fs_readlink(dest)
		if link then
			return ("symlink to %s"):format(link)
		end
	end
	return "different content"
end

---Install a symlink from dest to src without clobbering user-owned paths.
local function install_link(src, dest, auto)
	local state = existing_state(src, dest)
	if state == "ok" then
		return "ok"
	elseif state then
		return "conflict", ("%s already exists (%s); left untouched"):format(dest, state)
	end
	if not auto then
		return "missing", ("%s is not installed"):format(dest)
	end
	local parent = vim.fn.fnamemodify(dest, ":h")
	if not is_dir(parent) then
		vim.fn.mkdir(parent, "p")
	end
	local ok, err = vim.uv.fs_symlink(src, dest)
	if not ok then
		-- Filesystems without symlink support: fall back to a copy.
		local content = read_file(src)
		if content then
			ok, err = write_file(dest, content)
		end
	end
	if not ok then
		return "missing", ("could not install %s: %s"):format(dest, tostring(err))
	end
	return "installed", ("linked %s -> %s"):format(dest, src)
end

local function shell_quote(s)
	return "'" .. tostring(s):gsub("'", "'\\''") .. "'"
end

---Does settings already carry an ask-agent-state hook for this event?
local function has_hook(hooks, event)
	local list = type(hooks) == "table" and hooks[event] or nil
	if type(list) ~= "table" then
		return false
	end
	for _, group in ipairs(list) do
		for _, hook in ipairs(type(group) == "table" and type(group.hooks) == "table" and group.hooks or {}) do
			if
				type(hook) == "table"
				and type(hook.command) == "string"
				and hook.command:find("ask-agent-state.sh", 1, true)
			then
				return true
			end
		end
	end
	return false
end

local CLAUDE_HOOKS = {
	{ event = "UserPromptSubmit", arg = "busy" },
	{ event = "Stop", arg = "idle" },
	{ event = "SessionStart", arg = "idle" },
	{ event = "SessionEnd", arg = "idle" },
}

---Install/verify the Claude hook script and merge the hook entries into settings.json.
local function sync_claude(auto)
	local home = home_dir()
	local claude_dir = vim.fs.joinpath(home, ".claude")
	if not is_dir(claude_dir) then
		return {
			id = "claude",
			label = "Claude Code hook",
			state = "not_detected",
			path = claude_dir,
			detail = "Claude Code config directory not found",
		}
	end
	local src = vim.fs.joinpath(plugin_root(), "extensions", "claude-ask-agent-state.sh")
	local dest = vim.fs.joinpath(claude_dir, "ask-agent-state.sh")
	local state, detail = install_link(src, dest, auto)
	if state == "conflict" or state == "missing" then
		return {
			id = "claude",
			label = "Claude Code hook",
			state = state,
			path = dest,
			detail = detail,
		}
	end
	local installed = state == "installed"

	local settings = vim.fs.joinpath(claude_dir, "settings.json")
	local settings_path = settings
	if exists(settings) then
		local target = real(settings)
		if target then
			settings_path = target
		end
	end
	local existing = exists(settings_path) and read_file(settings_path) or nil
	local data = {}
	if existing and existing:match("%S") then
		local ok, decoded = pcall(vim.json.decode, existing)
		if not ok or type(decoded) ~= "table" then
			return {
				id = "claude",
				label = "Claude Code hook",
				state = "conflict",
				path = settings,
				detail = "settings.json is not valid JSON; hooks were not added",
			}
		end
		data = decoded
	end
	if type(data.hooks) ~= "table" then
		data.hooks = {}
	end
	local changed = false
	local missing_events = {}
	for _, spec in ipairs(CLAUDE_HOOKS) do
		if not has_hook(data.hooks, spec.event) then
			missing_events[#missing_events + 1] = spec.event
		end
	end
	if #missing_events > 0 then
		if not auto then
			return {
				id = "claude",
				label = "Claude Code hook",
				state = "missing",
				path = settings,
				detail = ("hooks not registered for %s"):format(table.concat(missing_events, ", ")),
			}
		end
		for _, spec in ipairs(CLAUDE_HOOKS) do
			if not has_hook(data.hooks, spec.event) then
				if type(data.hooks[spec.event]) ~= "table" then
					data.hooks[spec.event] = {}
				end
				local cmd = ("sh %s %s"):format(shell_quote(dest), spec.arg)
				table.insert(data.hooks[spec.event], {
					hooks = { { type = "command", command = cmd, timeout = 5 } },
				})
				changed = true
			end
		end
	end
	if changed then
		if existing and not exists(settings .. ".ask-agent.bak") then
			write_file(settings .. ".ask-agent.bak", existing)
		end
		local ok, err = write_file(settings_path, vim.json.encode(data))
		if not ok then
			return {
				id = "claude",
				label = "Claude Code hook",
				state = "conflict",
				path = settings,
				detail = ("could not update settings.json: %s"):format(tostring(err)),
			}
		end
		installed = true
	end
	return {
		id = "claude",
		label = "Claude Code hook",
		state = installed and "installed" or "ok",
		path = dest,
		detail = installed and ("hooks added in %s"):format(settings) or "hook script and settings ready",
	}
end

---Install/verify the pi extension.
local function sync_pi(auto)
	local home = home_dir()
	local pi_agent = vim.fs.joinpath(home, ".pi", "agent")
	if not is_dir(pi_agent) then
		return {
			id = "pi",
			label = "pi extension",
			state = "not_detected",
			path = pi_agent,
			detail = "pi agent directory not found",
		}
	end
	local src = vim.fs.joinpath(plugin_root(), "extensions", "nvim-context.ts")
	local dest = vim.fs.joinpath(pi_agent, "extensions", "nvim-context.ts")
	local state, detail = install_link(src, dest, auto)
	return {
		id = "pi",
		label = "pi extension",
		state = state,
		path = dest,
		detail = detail,
	}
end

---@param opts? false|{ enabled?: boolean, auto_install?: boolean, pi?: boolean, claude?: boolean, home?: string }
function M.setup(opts)
	if opts == false then
		config.enabled = false
		statuses = {}
		return
	elseif type(opts) == "table" then
		config.enabled = opts.enabled ~= false
		config.auto_install = opts.auto_install ~= false
		config.pi = opts.pi ~= false
		config.claude = opts.claude ~= false
		config.home = opts.home
	end
	M.sync()
end

---Run the install/verification pass. Returns statuses and whether anything changed.
---@param force? boolean force auto-install even if setup disabled it
---@return table[] statuses, boolean changed
function M.sync(force)
	statuses = {}
	if not config.enabled and not force then
		return statuses, false
	end
	local auto = config.auto_install or force == true
	local changed = false
	if config.pi then
		local s = sync_pi(auto)
		statuses[#statuses + 1] = s
		changed = changed or s.state == "installed"
	end
	if config.claude then
		local s = sync_claude(auto)
		statuses[#statuses + 1] = s
		changed = changed or s.state == "installed"
	end
	return statuses, changed
end

---Current companion statuses (from the last setup/sync pass, or an on-demand sync).
---@return table[]
function M.statuses()
	if #statuses == 0 then
		return M.sync(false)
	end
	return statuses
end

---Self-heal entry point used by :AskAgentHealth.
---@return table[] statuses, boolean changed
function M.install()
	return M.sync(true)
end

return M
