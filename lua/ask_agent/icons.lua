-- lua/ask_agent/icons.lua
---@brief One icon per agent: pickers/notifications show at a glance who answers.
--
-- A single backend may host different agents (e.g. several picked up from tmux),
-- so icons resolve from "instance id" first and backend id second. Glyphs live in
-- common-use or Nerd Font (private-use) ranges and are written as literals here, so
-- a reader can see the mark itself instead of a codepoint. A sync process that
-- mangles private-use bytes can rewrite them with vim.fn.nr2char(0xF0C0B).
--
-- Override any of them with setup({ icons = { pi = "π" } }).
--
-- Everything the UI draws -- state marks, task marks, tree folds, spinner frames and
-- the dashboard header -- lives here too, under the "ui" group, so one table
-- overrides every glyph in the plugin:
--
--   setup({ icons = { claude = "", ui = { state = { done = "" }, header = "" } } })
--
local M = {}

local api = vim.api

---Unknown agents get a robot: nf-md-robot (U+F06A9)
M.fallback = ""

---Everything that is not an agent icon, so users can restyle the whole UI from one place.
local DEFAULTS = {
	-- dashboard winbar / notification prefix
	header = "",
	-- one mark per agent state (state.lua states)
	state = {
		blocked = "⚠",
		done = "✓",
		error = "✗",
		working = "◐",
		idle = "●",
		unknown = "◌",
		gone = "○",
	},
	-- one mark per task in the dashboard tree
	task = { queued = "◐", done = "✓", error = "✗" },
	-- tree decorations: fold, the leaf used for "no tasks"/plain rows, and the
	-- connectors drawn between an agent and its tasks
	tree = {
		collapsed = "▸",
		expanded = "▾",
		leaf = "·",
		vertical = "│",
		branch = "├",
		corner = "└",
		horizontal = "─",
	},
	-- root directory row in the dashboard: nf-md-folder (U+F024B)
	folder = "󰉋",
	-- metadata row icons: backend (robot), model (brain), tokens, cost, changes
	meta = {
		backend = "󰒋",
		model = "󰧑",
		tokens = "󰏫",
		cost = "󰄉",
		changes = "󰑚",
	},
	-- busy spinner; the first frame is used wherever animation is not possible
	spinner = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" },
}

local ui = vim.deepcopy(DEFAULTS)

local glyphs = {
	-- pi's mark is π
	pi = "π",
	-- Claude Code's spinner asterisk, also its product mark
	claude = "✻",
	-- any other CLI agent running in a terminal: nf-fa-terminal
	generic = "󱚠",
}

---Primary icon colour (brand colour). Unlisted keys return nil, and the caller
---inherits the foreground colour of its cell.
local colors = {
	-- Anthropic orange, Claude Code's brand colour
	claude = "#d97757",
}

---Per-instance accents: the same instance (same registration id + ts) always gets
---the same colour, so "that row in the list" and "that cell on the map" match up.
---Hues are deliberately spread out so neighbours stay distinguishable.
local accents = {
	"#7aa2f7", -- blue
	"#e0af68", -- amber
	"#9ece6a", -- green
	"#bb9af7", -- purple
	"#f7768e", -- red
	"#7dcfff", -- cyan
}

---Normalise an id to a key in glyphs ("claude-code" / "claude_code" -> "claude")
---@param key string|nil
---@return string|nil
local function base_key(key)
	if type(key) ~= "string" or key == "" then
		return nil
	end
	if glyphs[key] then
		return key
	end
	local base = key:lower():gsub("[^%w]+", "-"):match("^[%a]+")
	return (base and glyphs[base]) and base or nil
end

---@param key string|nil
---@return string|nil
local function lookup(key)
	local k = base_key(key)
	return k and glyphs[k] or nil
end

---Icon for an agent; falls back when unknown (never returns nil).
---@param key string|nil instance id or backend id
---@return string
function M.get(key)
	return lookup(key) or M.fallback
end

---Returns nil when nothing has been configured (for "should I use a default icon"
---decisions).
---@param key string|nil
---@return string|nil
function M.find(key)
	return lookup(key)
end

---Primary colour of an agent's icon; nil when unset (the caller falls back).
---@param key string|nil
---@return string|nil
function M.color(key)
	local k = base_key(key)
	return k and colors[k] or nil
end

local accent_cache = {}

---Stability key of an instance ("<id>:<ts>"): the same instance keeps its colour, a reused
---id (pid recycling) gets a fresh one.
---@param t table|nil
---@return string|nil
function M.key(t)
	if type(t) ~= "table" or t.id == nil then
		return nil
	end
	return ("%s:%s"):format(tostring(t.id), tostring(t.ts or ""))
end

---Per-instance colour: prefer key "<id>:<ts>", the result is stable across calls.
---@param key string|nil
---@return string|nil
function M.accent(key)
	if type(key) ~= "string" or key == "" then
		return nil
	end
	local hit = accent_cache[key]
	if hit then
		return hit
	end
	-- simple string hash (base 31): only needs to be stable, not uniform
	local h = 0
	for i = 1, #key do
		h = (h * 31 + key:byte(i)) % 2147483647
	end
	local color = accents[(h % #accents) + 1]
	accent_cache[key] = color
	return color
end

---A UI glyph (`icons.ui("state", "done")`, or `icons.ui("folder")` for a flat
---glyph); nil when the key is unknown.
---@param group string
---@param key string|nil
---@return string|nil
function M.ui(group, key)
	local g = ui[group]
	if type(g) == "table" then
		return key and g[key] or nil
	elseif key == nil and type(g) == "string" then
		return g
	end
	return nil
end

---Dashboard / notification header mark.
---@return string
function M.header()
	return ui.header
end

---Spinner frame (wraps), so pickers, the map and the dashboard share one cadence.
---@param frame integer|nil
---@return string
function M.spin(frame)
	local frames = ui.spinner
	return frames[((frame or 0) % #frames) + 1]
end

---@return string[]
function M.frames()
	return ui.spinner
end

---Highlight group name for an instance colour (already defined, ready to use).
---@param key string|nil
local accent_defined = {}

---@return string|nil
function M.accent_hl(key)
	local color = M.accent(key)
	if not color then
		return nil
	end
	local name = "AiInst" .. color:gsub("[^%w]+", "")
	-- the dashboard asks for this once per row per frame; a group is defined once
	if not accent_defined[name] then
		api.nvim_set_hl(0, name, { fg = color, default = true })
		accent_defined[name] = true
	end
	return name
end

---@param dst table
---@param src table
local function merge(dst, src)
	for k, v in pairs(src) do
		if type(v) == "table" and type(dst[k]) == "table" then
			merge(dst[k], v)
		elseif type(v) == "string" and v ~= "" then
			dst[k] = v
		end
	end
end

---@param map table<string, string>|nil agent glyphs, plus an optional `ui` group
---@param palette table<string, string>|nil colour overrides (hex)
function M.setup(map, palette)
	for k, v in pairs(map or {}) do
		if k == "fallback" and type(v) == "string" and v ~= "" then
			M.fallback = v
		elseif k == "ui" and type(v) == "table" then
			for group, value in pairs(v) do
				if group == "spinner" and type(value) == "table" then
					-- a frame list is replaced, not merged: a shorter list must not keep old frames
					ui.spinner = value
				elseif type(value) == "table" and type(ui[group]) == "table" then
					merge(ui[group], value)
				elseif type(value) == "string" and value ~= "" then
					ui[group] = value
				end
			end
		elseif type(v) == "string" and v ~= "" then
			glyphs[k] = v
		end
	end
	for k, v in pairs(palette or {}) do
		if type(v) == "string" and v ~= "" then
			colors[k] = v
		end
	end
end

---@return table<string, string|table>
function M.all()
	local out = vim.deepcopy(glyphs)
	out.ui = vim.deepcopy(ui)
	return out
end

return M
