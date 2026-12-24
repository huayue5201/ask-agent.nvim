-- lua/ask_agent/backends/tmux_agents.lua
---@brief Built-in generic terminal agent backends: any tmux pane whose command
---or window title matches a known agent gets discovered and driven without
---any user config. Claude has a dedicated module (state-file busy detection),
---so it is registered separately.

local generic = require("ask_agent.backends.generic")

local M = {}

local SPECS = {
	{ id = "codex", label = "Codex", match = { "codex" } },
	{ id = "opencode", label = "OpenCode", match = { "opencode" } },
	{ id = "gemini", label = "Gemini", match = { "gemini" } },
	{ id = "aider", label = "Aider", match = { "aider" } },
	{ id = "crush", label = "Crush", match = { "crush" } },
}

---Build the generic tmux backend for one known terminal agent.
---@param spec { id: string, label: string, match: string[], icon?: string }
function M.make(spec)
	local backend = generic.tmux({
		id = spec.id,
		label = spec.label,
		icon = spec.icon,
		panes = generic.tmux_panes(function(pane)
			local cmd = (pane.command or ""):lower()
			local title = (pane.title or ""):lower()
			for _, pat in ipairs(spec.match) do
				if cmd:find(pat, 1, true) or title:find(pat, 1, true) then
					return true
				end
			end
			return false
		end),
	})
	backend.auto_discovery = true
	return backend
end

---Fresh instances for all built-in terminal agents.
---@return table[]
function M.backends()
	local out = {}
	for _, spec in ipairs(SPECS) do
		out[#out + 1] = M.make(spec)
	end
	return out
end

M.SPECS = SPECS

return M
