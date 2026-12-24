-- lua/ask_agent/backends/claude.lua
---@brief Claude Code backend: tmux panes found by command name, busy state read
---from the marker files its hooks write.
--
-- Claude Code runs as a normal TUI in a tmux pane, so delivery is the generic
-- paste+enter path. The one thing tmux cannot answer is "is it thinking?", and
-- Claude Code has no place to ask -- hooks do. Install the companion script and
-- these hooks (see README, "Busy / idle"), then:
--
--   require("ask_agent").setup({ extra = { require("ask_agent.backends.claude").new() } })
--
-- Everything else (picker, status dots, queueing notice, batch sends) is core.

local generic = require("ask_agent.backends.generic")

local M = {}

---Default marker directory: $XDG_CACHE_HOME/ask-agent/claude (~/.cache/ask-agent/claude).
---@return string
function M.default_state_dir()
	local base = vim.env.XDG_CACHE_HOME
	if not base or base == "" then
		base = vim.fs.joinpath(vim.env.HOME or "~", ".cache")
	end
	return vim.fs.joinpath(base, "ask-agent", "claude")
end

---Build the backend.
---@param opts? { id?: string, label?: string, command?: string, command_pattern?: string,
---               state_dir?: string, field?: "id"|"cwd"|fun(target: table): string,
---               ttl?: integer, keys_after?: string }
---@return table backend
function M.new(opts)
	opts = opts or {}
	-- `command_pattern` is a Lua pattern for the pane's command (`"claude$"`), while
	-- tmux_panes() takes a predicate -- so the pattern is wrapped, not passed through.
	local panes = opts.command_pattern
			and generic.tmux_panes(function(pane)
				return pane.command ~= nil and pane.command:find(opts.command_pattern) ~= nil
			end)
		or generic.tmux_panes(function(pane)
			-- Wrapper-launched Claude can show node/bun as the command; the title still says claude.
			local cmd = (pane.command or ""):lower()
			local title = (pane.title or ""):lower()
			local want = (opts.command or "claude"):lower()
			return cmd:find(want, 1, true) ~= nil or title:find(want, 1, true) ~= nil
		end)
	-- Keep probe informative: tmux_panes_by_cmd also exposes .pattern, but the predicate
	-- above intentionally does not, so probe accepts any live pane.
	return generic.tmux({
		id = opts.id or "claude",
		label = opts.label or "Claude Code",
		panes = panes,
		keys_after = opts.keys_after,
		-- Hooks write {"busy": true} keyed by cwd; missing markers simply mean "unknown",
		-- so a machine without the hooks installed still works (everything shows as idle).
		busy = generic.state_file(opts.state_dir or M.default_state_dir(), {
			field = opts.field or "cwd",
			ttl = opts.ttl,
		}),
	})
end

return M
