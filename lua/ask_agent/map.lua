-- lua/ask_agent/map.lua
---@brief Floating map: draw cells from the active layout adapter's real split layout; pressing a cell's letter sends to
---the agent in that pane.
--
-- Only used when a layout adapter reports geometry and at least two candidates can be located on it (see
--lua/ask_agent/layouts/init.lua); otherwise the caller falls back to vim.ui.select.
-- Interaction: each cell shows "icon + letter" (a, b, c... in candidate order); press the letter to pick directly;
-- h/j/k/l move to the adjacent cell in that direction; a click on a cell also works; q or <Esc> cancels.
-- Several layout windows (rex tabs) become tabs on one canvas: digits 1-9 switch the drawn layout, letters keep
-- pointing at the same agent on every tab, and the header row names the tabs (the active one, and which have a busy
-- agent). Digits never pick an agent: picking is always a letter or <CR>.
-- The canvas is a read-only static image: no cursor (Cursor is mapped to the background color), no footer help text.
-- Labels are centered in the area still visible after floating panes cover part of their cell; when too narrow, only the letter remains.
local api = vim.api
local M = {}

----------------------------------------------------------------------
-- Options
----------------------------------------------------------------------

--- Where the canvas sits between these bounds, and how the selected cell is labelled.
--- Fraction fields (`width`, `height`) are shares of the editor, the `min_*`/`max_*` fields
--- clamp the result in cells, so the map stays readable on a small screen and stops
--- growing on a huge one.
local conf = {
	width = 0.25,
	min_width = 12,
	max_width = 32,
	height = 0.20,
	min_height = 3,
	max_height = 9,
	-- `name = false` keeps the map to letters only
	name = true,
	-- Fewest columns a shortened name may take; below that the letter is kept
	name_min = 3,
	-- When true the state badge is dropped before the name is cut to `name_min`
	name_over_badge = true,
	-- Grow the canvas so every split band still gets a cell (see M.size); `false` keeps the
	-- fixed fraction of the editor
	fit = true,
}

--- Configure the map canvas and its labels (all fields optional).
---@param opts? table
function M.setup(opts)
	opts = opts or {}
	for key, value in pairs(opts) do
		local default = conf[key]
		if default ~= nil and type(value) == type(default) then
			conf[key] = value
		end
	end
end

-- Extmark namespace for the map buffer (backgrounds/highlights rely on it)
local NS = api.nvim_create_namespace("ai_map")
-- Number of distinct pane colors defined by define_hl(); geometry entries cycle through them.
local pane_color_count = 0

--- Colors: mirror the terminal panel palette (tab-terminal) so the map keeps
--- the same canvas/pane hierarchy even when that plugin is not installed.
local function palette()
	local function pick(name, attr)
		local ok, got = pcall(api.nvim_get_hl, 0, { name = name, link = false })
		return ok and type(got) == "table" and got[attr] or nil
	end
	local bg = pick("Normal", "bg")
	local fg = pick("Normal", "fg")
	local accent = pick("Function", "fg") or pick("Title", "fg") or pick("Special", "fg") or fg
	local green = pick("DiagnosticOk", "fg") or pick("Added", "fg") or pick("DiffAdd", "fg") or accent
	local dim = pick("Comment", "fg") or pick("NonText", "fg") or fg
	return {
		fg = fg,
		green = green,
		dim = dim,
		bg = bg,
		panel_bg = pick("Pmenu", "bg"),
		chip_fg = fg,
	}
end

local function define_hl()
	local p = palette()
	local function pick(name, attr)
		local ok, got = pcall(api.nvim_get_hl, 0, { name = name, link = false })
		return ok and type(got) == "table" and got[attr] or nil
	end
	---@param a integer|string|nil
	---@param b integer|string|nil
	---@param ratio number weight of b
	local function blend(a, b, ratio)
		local function rgb(c)
			if type(c) == "string" and #c == 7 and c:sub(1, 1) == "#" then
				return tonumber(c:sub(2, 3), 16), tonumber(c:sub(4, 5), 16), tonumber(c:sub(6, 7), 16), "hex"
			end
			if type(c) ~= "number" then
				return nil
			end
			return math.floor(c / 0x10000) % 0x100, math.floor(c / 0x100) % 0x100, c % 0x100, "int"
		end
		local ar, ag, ab, a_kind = rgb(a)
		local br, bgc, bb = rgb(b)
		if not ar or not br then
			return a or b
		end
		ratio = ratio or 0.5
		local function mix(x, y)
			return math.floor(x + (y - x) * ratio + 0.5)
		end
		local r, g, bl = mix(ar, br), mix(ag, bgc), mix(ab, bb)
		if a_kind == "hex" then
			return ("#%02x%02x%02x"):format(r, g, bl)
		end
		return r * 0x10000 + g * 0x100 + bl
	end
	local bg = p.bg or 0x1e1e2e
	local fg = p.fg or p.chip_fg or 0xcdd6f4
	local green = p.green or 0xa6e3a1
	local dim = p.dim or fg
	-- Same derivation as tab-terminal: panel is darker than the editor, the
	-- canvas strip darker still, and chips sit one step above the strip.
	local panel = p.panel_bg or blend(bg, 0x000000, 0.35) or bg
	if panel == bg then
		panel = blend(bg, fg, 0.06) or bg
	end
	local bar_strip = blend(panel, 0x000000, 0.40) or panel
	local chip_bg = blend(bar_strip, fg, 0.13) or panel
	local chip_fg = blend(bar_strip, fg, 0.55) or fg
	api.nvim_set_hl(0, "AiMapBg", { bg = bar_strip, fg = dim })
	-- One distinct color per pane instead of box-drawing lines: each pane's background
	-- is tinted with its own hue, with stronger variants for agent cells and selection.
	local seen = {}
	local pane_colors = {}
	local function add_color(c)
		if c and not seen[c] then
			seen[c] = true
			pane_colors[#pane_colors + 1] = c
		end
	end
	for _, name in ipairs({
		"DiagnosticError",
		"DiagnosticWarn",
		"DiagnosticInfo",
		"DiagnosticOk",
		"Function",
		"Special",
		"Statement",
		"Type",
	}) do
		add_color(pick(name, "fg"))
	end
	for _, c in ipairs({ 0xf38ba8, 0x89b4fa, 0xa6e3a1, 0xf9e2af, 0xcba6f7, 0x94e2d5, 0x89dceb, 0xfab387 }) do
		add_color(c)
	end
	pane_color_count = #pane_colors
	for i, c in ipairs(pane_colors) do
		local pane_bg = blend(chip_bg, c, 0.20)
		local agent_bg = blend(chip_bg, c, 0.36)
		local sel_bg = blend(blend(chip_bg, c, 0.58), green, 0.22)
		api.nvim_set_hl(0, "AiMapPane" .. i, { bg = pane_bg, fg = dim })
		api.nvim_set_hl(0, "AiMapAgent" .. i, { bg = agent_bg, fg = blend(c, chip_fg, 0.30) })
		api.nvim_set_hl(0, "AiMapSel" .. i, {
			bg = sel_bg,
			fg = blend(c, chip_fg, 0.16),
			bold = true,
		})
		-- Floating panes (panes floated out of the tiled layer) are slightly brighter so the overlap hierarchy is visible
		api.nvim_set_hl(0, "AiMapFloat" .. i, { bg = blend(pane_bg, chip_fg, 0.14), fg = dim })
		api.nvim_set_hl(0, "AiMapFloatAgent" .. i, {
			bg = blend(agent_bg, chip_fg, 0.14),
			fg = blend(c, chip_fg, 0.30),
		})
		api.nvim_set_hl(0, "AiMapFloatSel" .. i, {
			bg = blend(sel_bg, chip_fg, 0.14),
			fg = blend(c, chip_fg, 0.16),
			bold = true,
		})
	end
	-- Keep the unnumbered groups as defaults for consumers that inspect the old names.
	local c1 = pane_colors[1]
	api.nvim_set_hl(0, "AiMapPane", { bg = blend(chip_bg, c1, 0.20), fg = dim })
	api.nvim_set_hl(0, "AiMapAgent", { bg = blend(chip_bg, c1, 0.36), fg = blend(c1, chip_fg, 0.30) })
	api.nvim_set_hl(0, "AiMapSel", { bg = blend(blend(chip_bg, c1, 0.58), green, 0.22), fg = blend(c1, chip_fg, 0.16), bold = true })
	api.nvim_set_hl(0, "AiMapFloat", { bg = blend(blend(chip_bg, c1, 0.20), chip_fg, 0.14), fg = dim })
	api.nvim_set_hl(0, "AiMapFloatSel", {
		bg = blend(blend(blend(chip_bg, c1, 0.58), green, 0.22), chip_fg, 0.14),
		fg = blend(c1, chip_fg, 0.16),
		bold = true,
	})
	-- Tab strip: one row above the layout. The active tab borrows the selection color, so
	-- "where I am" reads the same as "what I picked"; a busy tab carries a dot.
	api.nvim_set_hl(0, "AiMapTab", { bg = bar_strip, fg = chip_fg })
	api.nvim_set_hl(0, "AiMapTabActive", { bg = blend(chip_bg, green, 0.34), fg = green, bold = true })
	-- Status badge colors: foreground only, layered on top of the cell background
	local function state_fg(names, fallback)
		for _, name in ipairs(names) do
			local ok, got = pcall(api.nvim_get_hl, 0, { name = name, link = false })
			if ok and type(got) == "table" and got.fg then
				return got.fg
			end
		end
		return fallback
	end
	api.nvim_set_hl(0, "AiMapWorking", { fg = state_fg({ "DiagnosticInfo", "Function" }, chip_fg) })
	api.nvim_set_hl(0, "AiMapBlocked", { fg = state_fg({ "DiagnosticWarn", "WarningMsg" }, green) })
	api.nvim_set_hl(0, "AiMapDone", { fg = state_fg({ "DiagnosticOk", "Added" }, green) })
	api.nvim_set_hl(0, "AiMapError", { fg = state_fg({ "DiagnosticError", "ErrorMsg" }, green) })
	api.nvim_set_hl(0, "AiMapGone", { fg = dim })
	api.nvim_set_hl(0, "AiMapIdle", { fg = dim })
end

--- Badge highlight for a state name (see ask_agent.state).
local function state_group(state)
	if state == "working" then
		return "AiMapWorking"
	elseif state == "blocked" then
		return "AiMapBlocked"
	elseif state == "done" then
		return "AiMapDone"
	elseif state == "error" then
		return "AiMapError"
	elseif state == "gone" then
		return "AiMapGone"
	end
	return "AiMapIdle"
end

-- Icons use the agent's own brand color: set fg only, the background still comes from the cell group
-- (extmark hl_group accepts an array; the latter is layered on top of the former)
local icon_groups = {}
local function icon_group(color)
	if type(color) ~= "string" or color == "" then
		return nil
	end
	local name = "AiMapIcon" .. color:gsub("[^%w]", "")
	if not icon_groups[name] then
		api.nvim_set_hl(0, name, { fg = color, default = true })
		icon_groups[name] = true
	end
	return name
end

--- Combine a base group and an overlay group into an hl_group extmark can use
local function hl(base, extra)
	if extra then
		return { base, extra }
	end
	return base
end

----------------------------------------------------------------------
-- Canvas: one cell per display column; wide characters take two cells (the second has ch = "" as a continuation)
----------------------------------------------------------------------

local function grid_new(W, H)
	local g = {}
	for y = 1, H do
		g[y] = {}
		for x = 1, W do
			g[y][x] = { ch = " ", group = "AiMapBg" }
		end
	end
	return g
end

local function fill(g, y0, y1, x0, x1, group)
	for y = y0, y1 do
		for x = x0, x1 do
			g[y][x] = { ch = " ", group = group }
		end
	end
end

local textmod = require("ask_agent.text")
local chars = textmod.chars

local function text(g, y, x0, x1, str, group)
	local col = x0
	for _, ch in ipairs(chars(str)) do
		local w = vim.fn.strdisplaywidth(ch)
		if col + w - 1 > x1 then
			break
		end
		g[y][col] = { ch = ch, group = group }
		for k = 1, w - 1 do
			g[y][col + k] = { ch = "", group = group }
		end
		col = col + w
	end
end

--- A highlight group may be a string or an array (overlay); compare adjacent segments by content rather than reference
local function group_key(grp)
	if type(grp) == "table" then
		return table.concat(grp, ",")
	end
	return grp or "AiMapBg"
end

--- Flatten the canvas into lines + per-line "byte range → highlight group" segments
local function rows_of(g, W, H)
	local lines, segs = {}, {}
	for y = 1, H do
		local parts, row_segs = {}, {}
		local byte, run_group, run_key, run_start = 0, nil, nil, 0
		for x = 1, W do
			local cell = g[y][x] or { ch = " ", group = "AiMapBg" }
			local ch, grp = cell.ch or " ", cell.group or "AiMapBg"
			local key = group_key(grp)
			if key ~= run_key then
				if run_group then
					table.insert(row_segs, { run_start, byte, run_group })
				end
				run_group, run_key, run_start = grp, key, byte
			end
			table.insert(parts, ch)
			byte = byte + #ch
		end
		if run_group then
			table.insert(row_segs, { run_start, byte, run_group })
		end
		lines[y] = table.concat(parts)
		segs[y] = row_segs
	end
	return lines, segs
end

----------------------------------------------------------------------
-- Layout → canvas
----------------------------------------------------------------------

-- Candidates → keys: a, b, c… 22 of them (h/j/k/l are reserved). Digits are tabs now, so a
-- 23rd candidate gets no letter (its cell keeps icon and badge and is reachable by cursor/click).
local ALPHABET = "abcdefghijklmnopqrstuvwxyz"
-- h/j/k/l are reserved for directional movement: with more than 7 candidates the 8th candidate's letter would be h
-- and collide with "move left", so skip those four when assigning letters.
local RESERVED = { h = true, j = true, k = true, l = true }
local LETTERS = {}
for i = 1, #ALPHABET do
	local ch = ALPHABET:sub(i, i)
	if not RESERVED[ch] then
		LETTERS[#LETTERS + 1] = ch
	end
end

--- Rectangle → character cells (1-based, inclusive, y grows downward).
--
-- Edges are rounded, not sizes: two adjacent panes then share the exact same boundary, so a
-- 30/70 split never leaves a one-cell gap or overlap and the proportions cannot drift as the
-- canvas shrinks. Rounding widths independently (the old way) made `x1` of one pane and `x` of
-- its neighbour two unrelated numbers.
local function cells_of(rect, W, H)
	local x = math.min(math.max(math.floor(rect[1] * W + 0.5) + 1, 1), W)
	local y = math.min(math.max(math.floor(rect[2] * H + 0.5) + 1, 1), H)
	local x1 = math.min(math.max(math.floor((rect[1] + rect[3]) * W + 0.5), x), W)
	local y1 = math.min(math.max(math.floor((rect[2] + rect[4]) * H + 0.5), y), H)
	return x, y, x1, y1
end

--- Put only a letter in the cell; panes without a candidate stay empty and express layout through background color and seams
local function pane_label(item)
	if not item then
		return ""
	end
	return item.letter or ""
end

--- Center a piece of text in a cell (place nothing if it does not fit)

--- Find a contiguous run inside the cells that remain visible after floating panes cover them, and place the label there; returns y, start, stop.
--- Start from the center of the visible bbox; when a floating pane covers the center, move to the visible run closest to it.
---@param t table geometry entry
---@param owner table<integer, table<integer, table>> current owner of each cell (later floating panes overwrite earlier ones)
---@param need integer required contiguous display width
---@return integer? y, integer? x, integer? stop
local function place_label(t, owner, need)
	local minx, maxx, miny, maxy = math.huge, -1, math.huge, -1
	for y = t.y0, t.y1 do
		for x = t.x0, t.x1 do
			if owner[y] and owner[y][x] == t.pane then
				if x < minx then
					minx = x
				end
				if x > maxx then
					maxx = x
				end
				if y < miny then
					miny = y
				end
				if y > maxy then
					maxy = y
				end
			end
		end
	end
	if maxx < minx or maxy < miny then
		return nil
	end
	local cx, cy = (minx + maxx) / 2, (miny + maxy) / 2
	local best, best_score
	for y = miny, maxy do
		local start
		for x = minx, maxx + 1 do
			local vis = x <= maxx and owner[y] and owner[y][x] == t.pane
			if vis then
				start = start or x
			elseif start then
				local len = x - start
				if len >= need then
					local at = start + math.floor((len - need) / 2)
					-- Pick by straight-line distance from "label center → visible-area center": uncovered cells land exactly at the center;
					-- when a floating pane covers the center, shift up/down a row rather than lose horizontal centering.
					local dx = at + (need - 1) / 2 - cx
					local dy = y - cy
					local score = dx * dx + dy * dy
					if not best_score or score < best_score then
						best, best_score = { y, at, start + len - 1 }, score
					end
				end
				start = nil
			end
		end
	end
	if not best then
		return nil
	end
	return best[1], best[2], best[3]
end

--- Convert adapter leaf geometry into character cells (1-based, top-left inclusive), marking those "too small for a label"
---@param panes table[]
---@param by_pane table<string, table>
---@param W integer
---@param H integer
---@param yoff? integer rows reserved above the layout (the tab strip); shifting here keeps every
---other pass (fill, owner, labels, hit) working on one coordinate space
---@return table[] geom  { { pane, item, x0, y0, x1, y1 } }
local function geometry(panes, by_pane, W, H, yoff)
	yoff = yoff or 0
	local out = {}
	for _, pane in ipairs(panes) do
		local item = by_pane[pane.id]
		local x0, y0, x1, y1 = cells_of(pane.rect, W, H)
		table.insert(out, {
			pane = pane,
			item = item,
			x0 = x0,
			y0 = y0 + yoff,
			x1 = x1,
			y1 = y1 + yoff,
		})
	end
	return out
end

--- Draw the header row: either the tab strip or a clipping notice. Returns the cell → tab
--- map so a click on a tab switches to it (the strip is the only discoverable part of the map).
---@param g table canvas
---@param header table { tabs = table[] } or { notice = string }
---@param W integer
---@return table<integer, integer>|nil tab_at
local function draw_header(g, header, W)
	if header.notice then
		text(g, 1, 1, W, header.notice, "AiMapTab")
		return nil
	end
	local tab_at = {}
	local x = 1
	for i, tab in ipairs(header.tabs or {}) do
		if i > 9 then
			break
		end
		-- Tab number, then the window name when rex has one; the dot says "a busy agent lives here"
		local chunk = tostring(tab.n) .. (tab.label and (" " .. tab.label) or "")
		local w = vim.fn.strdisplaywidth(chunk)
		local dot_w = tab.busy and 2 or 0
		if x + w + dot_w - 1 > W then
			-- Out of room: mark the cut. The remaining tabs are still reachable by their digit.
			if x <= W then
				text(g, 1, x, W, "…", "AiMapTab")
			end
			break
		end
		local group = tab.active and "AiMapTabActive" or "AiMapTab"
		text(g, 1, x, x + w + dot_w - 1, chunk, group)
		for xx = x, x + w + dot_w - 1 do
			tab_at[xx] = i
		end
		x = x + w
		if tab.busy then
			-- Foreground only: the tab background stays, the dot borrows the running color
			text(g, 1, x, x + 1, " ●", hl(group, "AiMapWorking"))
			x = x + 2
		end
		x = x + 1 -- one blank column between tabs
	end
	return tab_at
end

--- Draw the rail: one row under the canvas for agents that have no position on it (a desktop
--- app, an agent in another host). They keep the same letter they have in the list, so "a" means
--- the same agent in the map, on the rail, and in the list; without this they would simply vanish
--- from the map (and a map with a desktop app installed would look like the app was not running).
---@param g table canvas
---@param y integer row
---@param W integer
---@param rail table[] items with letter/icon/name
---@param sel table|nil selected item
---@return table<integer, table>|nil hit cell → item
local function draw_rail(g, y, W, rail, sel)
	local hit, x = nil, 1
	for i, it in ipairs(rail) do
		local name = (type(it.name) == "string" and it.name) or tostring(it.label or "")
		local glyph = (type(it.icon) == "string" and it.icon ~= "") and it.icon or nil
		local lead = (i == 1 and "" or " · ") .. (it.letter or "")
		local head = lead .. (glyph and (" " .. glyph) or "")
		local body = head .. " " .. name
		local avail = W - x + 1
		if vim.fn.strdisplaywidth(lead) > avail then
			return hit
		end
		if vim.fn.strdisplaywidth(body) > avail then
			-- A desktop app's label can be a full "project / conversation" line: shorten
			-- it instead of dropping the rail entry (and its letter) off the edge.
			local name_avail = avail - vim.fn.strdisplaywidth(head .. " ")
			local fitted = name_avail > 0 and textmod.fit(name, name_avail, { min = 1 }) or nil
			body = fitted and (head .. " " .. fitted) or lead
			if vim.fn.strdisplaywidth(body) > avail then
				return hit
			end
		end
		local w = vim.fn.strdisplaywidth(body)
		local group = (sel == it) and "AiMapSel" or "AiMapAgent"
		text(g, y, x, W, body, hl(group, "Bold"))
		hit = hit or {}
		for col = x, math.min(W, x + w - 1) do
			hit[col] = it
		end
		x = x + w
	end
	return hit
end

--- Draw one frame. The whole area is cells, with no footer — content is fixed and does not jump with candidate count.
---@param frame? integer animation frame (0,1,2,...): items carrying `status_frames` swap their icon per frame
---@param header? table row 1 content (tabs or notice), see draw_header
--- Background group of one pane cell: selected agent / agent / floating pane / empty pane.
---@param t table geometry entry (pane + item)
---@param sel table|nil selected item
---@return string
local function cell_group(t, sel)
	local float = t.pane.kind == "floating"
	local idx = t.color or 1
	if not t.item then
		return (float and "AiMapFloat" or "AiMapPane") .. idx
	end
	if sel == t.item then
		return (float and "AiMapFloatSel" or "AiMapSel") .. idx
	end
	return (float and "AiMapFloatAgent" or "AiMapAgent") .. idx
end

local function paint(panes, by_pane, W, H, sel, frame, header, rail)
	local yoff = header and 1 or 0
	local rail_rows = (rail and #rail > 0) and 1 or 0
	local geom = geometry(panes, by_pane, W, math.max(1, H - yoff - rail_rows), yoff)
	local g = grid_new(W, H)
	local bottom = math.max(1, H - rail_rows)
	local tab_hit
	if header then
		tab_hit = draw_header(g, header, W)
	end
	local hit, owner = {}, {}
	local clipped = 0
	for i, t in ipairs(geom) do
		t.color = ((i - 1) % math.max(1, pane_color_count)) + 1
		fill(g, t.y0, t.y1, t.x0, t.x1, cell_group(t, sel))
		for y = t.y0, t.y1 do
			hit[y] = hit[y] or {}
			owner[y] = owner[y] or {}
			for x = t.x0, t.x1 do
				hit[y][x] = t.item
				owner[y][x] = t.pane
			end
		end
	end

	-- Labels are placed in a second pass: floating panes cover the center of the pane underneath, so writing them in the first pass
	-- would make covered labels disappear (the visible part would have no label). So only search cells that still have their
	-- own background color, and center the label within that visible area.
	for _, t in ipairs(geom) do
		local letter = pane_label(t.item)
		-- A cell without a letter (past the alphabet) still draws its icon and badge; only an
		-- empty pane has nothing to place.
		if t.item or letter ~= "" then
			local group = cell_group(t, sel)
			-- Cell content: agent glyph + space + text + space + status badge.
			-- The badge is a spinner for a running turn and a state glyph otherwise.
			local icon = t.item and t.item.icon or nil
			if icon == "" then
				icon = nil
			end
			local letter_w = vim.fn.strdisplaywidth(letter)
			local status = t.item and t.item.status_glyph or nil
			local frames = t.item and t.item.status_frames
			if frames and #frames > 0 then
				status = frames[((frame or 0) % #frames) + 1]
			end
			if status == "" then
				status = nil
			end
			local icon_w = icon and vim.fn.strdisplaywidth(icon) or 0
			local status_w = status and vim.fn.strdisplaywidth(status) or 0

			-- Only the selected cell is asked for a name: everywhere else stays a letter, so the map
			-- keeps its shape no matter how long the names are. A name that does not fit (not even
			-- shortened) falls back to the letter, so `body` starts out as the letter.
			local body, body_w = letter, letter_w
			local name = conf.name and t.item and sel == t.item and t.item.name or nil
			if type(name) ~= "string" or name == "" then
				name = nil
			end

			local y, x, stop
			if name then
				local name_w = vim.fn.strdisplaywidth(name)
				local pad = icon and (icon_w + 1) or 0
				local ny, nx, nstop = place_label(t, owner, pad + name_w + (status and (1 + status_w) or 0))
				if not ny and status then
					-- Same trade-off as below: the badge goes before the name gets truncated
					ny, nx, nstop = place_label(t, owner, pad + name_w)
					if ny then
						status, status_w = nil, 0
					end
				end
				if ny then
					y, x, stop, body, body_w = ny, nx, nstop, name, name_w
				end
			end

			if not y then
				local need = (icon and (icon_w + 1) or 0) + letter_w
				if status then
					need = need + 1 + status_w
				end
				-- A bare badge-less cell still needs one column, otherwise "fits" would be true
				-- for a pane with no room at all and clipping would go unreported
				if need < 1 then
					need = 1
				end
				y, x, stop = place_label(t, owner, need)
				if not y and status then
					-- Narrow pane: the state badge is the first thing to drop
					status, need = nil, (icon and (icon_w + 1) or 0) + letter_w
					y, x, stop = place_label(t, owner, need)
				end
				if not y and icon then
					icon, icon_w = nil, 0
					y, x, stop = place_label(t, owner, letter_w)
				end
				if y and name then
					-- The visible run is too narrow for the whole name: shorten it into the cells the
					-- letter would have used. Under three columns a name is noise, keep the letter.
					local avail = (stop - x + 1) - (icon and (icon_w + 1) or 0)
					-- nil when nothing readable fits: the map then keeps the plain letter
					local fitted = textmod.fit(name, avail - (status and (1 + status_w) or 0), { min = 3 })
					if status and conf.name_over_badge then
						-- A badge is worth less than a readable piece of the name: when the badge is
						-- the reason the name is cut down to a couple of characters, drop it.
						local roomy = textmod.fit(name, avail, { min = 3 })
						if
							roomy
							and vim.fn.strdisplaywidth(roomy) >= 4
							and (not fitted or vim.fn.strdisplaywidth(roomy) > vim.fn.strdisplaywidth(fitted) + 1)
						then
							fitted, status, status_w = roomy, nil, 0
						end
					end
					if fitted then
						local fitted_w = vim.fn.strdisplaywidth(fitted)
						if fitted_w >= conf.name_min then
							body, body_w = fitted, fitted_w
						end
					end
				end
			end

			if y then
				local cx = x
				if icon then
					text(g, y, cx, stop, icon, hl(group, icon_group(t.item.icon_hl)))
					cx = cx + icon_w + 1
				end
				text(g, y, cx, stop, body, hl(group, "Bold"))
				cx = cx + body_w
				if status then
					text(g, y, cx + 1, stop, status, hl(group, state_group(t.item.status_state)))
				end
			elseif t.item then
				-- No contiguous run wide enough for even a letter: this agent has no cell to
				-- be pointed at, and the header says so instead of letting it vanish.
				clipped = clipped + 1
			end
		end
	end

	-- The rail goes last, so the layout keeps its own rows and a rail entry can never cover a pane
	if rail_rows > 0 then
		local rail_hit = draw_rail(g, H, W, rail, sel)
		if rail_hit then
			hit[H] = hit[H] or {}
			for x, item in pairs(rail_hit) do
				hit[H][x] = item
			end
		end
	end

	local rows, segs = rows_of(g, W, H)
	return { lines = rows, segs = segs, hit = hit, tab_hit = tab_hit, clipped = clipped }
end

---Is `inner` entirely inside `outer` (a floating pane over a tiled one)?
---@param outer number[] {x, y, w, h}
---@param inner number[] {x, y, w, h}
---@return boolean
local function covers(outer, inner)
	return outer[1] <= inner[1] + 1e-9
		and outer[2] <= inner[2] + 1e-9
		and outer[1] + outer[3] >= inner[1] + inner[3] - 1e-9
		and outer[2] + outer[4] >= inner[2] + inner[4] - 1e-9
end

--- Directional selection: the nearest pane from `from` in direction `dir` (h/j/k/l)
---@param panes table[]
---@param from table|nil
---@param dir string
---@return table|nil
local function neighbour(panes, from, dir)
	if not from or not from.rect then
		return nil
	end
	local horizontal = dir == "h" or dir == "l"
	local r0 = from.rect
	local fcx, fcy = r0[1] + r0[3] / 2, r0[2] + r0[4] / 2

	-- A floating pane sits on top of some pane: all four of its edges are inside that pane, so directional neighbour search always
	-- comes up empty (that is why you cannot get back). So first find "who contains me", and let all four directions move to it.
	local holder, holder_area
	for _, pane in ipairs(panes) do
		local r = pane.rect
		if r and pane.id ~= from.id and covers(r, r0) then
			local area = r[3] * r[4]
			if not holder_area or area < holder_area then
				holder, holder_area = pane, area
			end
		end
	end
	if holder then
		return holder
	end

	-- Pick neighbours by "edge-to-edge gap" rather than center distance: center distance makes a distant floating pane look closer
	-- than an adjacent split (small floating pane, offset center); only gap 0 is truly adjacent.
	local best, best_score
	for _, pane in ipairs(panes) do
		local r = pane.rect
		if r and pane.id ~= from.id then
			local cx, cy = r[1] + r[3] / 2, r[2] + r[4] / 2
			local gap
			if dir == "h" then
				gap = r0[1] - (r[1] + r[3])
			elseif dir == "l" then
				gap = r[1] - (r0[1] + r0[3])
			elseif dir == "j" then
				gap = r[2] - (r0[2] + r0[4])
			else
				gap = r0[2] - (r[2] + r[4])
			end
			if gap >= -1e-6 then
				local cross = horizontal and math.abs(cy - fcy) or math.abs(cx - fcx)
				local score = gap * 4 + cross
				if not best_score or score < best_score then
					best, best_score = pane, score
				end
			end
		end
	end
	if best then
		return best
	end

	-- A full-height pane (the whole left column) has no "adjacent" block when moving up/down, so only then fall back to center-point
	-- search: cross the boundary into the upper/lower half of the other column. Floating panes contained by itself do not participate (not neighbours).
	for _, pane in ipairs(panes) do
		local r = pane.rect
		if r and pane.id ~= from.id and not covers(r0, r) then
			local cx, cy = r[1] + r[3] / 2, r[2] + r[4] / 2
			local along = horizontal and (cx - fcx) or (cy - fcy)
			local forward = ((dir == "l" or dir == "j") and along > 1e-6)
				or ((dir == "h" or dir == "k") and along < -1e-6)
			if forward then
				local cross = horizontal and math.abs(cy - fcy) or math.abs(cx - fcx)
				local score = cross * 4 + math.abs(along)
				if not best_score or score < best_score then
					best, best_score = pane, score
				end
			end
		end
	end
	return best
end

--- Number of one-cell-wide bands along each axis, ignoring floating panes (their edges are
--- decoration, not columns). The canvas needs at least three columns per band, or several panes
--- are rounded into the same cell and become unreachable.
---@param windows table[]
---@return integer columns, integer rows
local function bands(windows)
	local xs, ys = {}, {}
	for _, w in ipairs(windows) do
		for _, p in ipairs(w.panes or {}) do
			if p.rect and p.kind ~= "floating" then
				xs[math.floor(p.rect[1] * 1000 + 0.5)] = true
				xs[math.floor((p.rect[1] + p.rect[3]) * 1000 + 0.5)] = true
				ys[math.floor(p.rect[2] * 1000 + 0.5)] = true
				ys[math.floor((p.rect[2] + p.rect[4]) * 1000 + 0.5)] = true
			end
		end
	end
	local function count(t)
		local n = 0
		for _ in pairs(t) do
			n = n + 1
		end
		return math.max(1, n - 1)
	end
	return count(xs), count(ys)
end

--- Size of the map canvas, in cells.
---@param windows? table[] layout windows (see M.select); omitted = the configured size only
---@return integer W, integer H
function M.size(windows)
	local W = math.floor(vim.o.columns * conf.width + 0.5)
	local H = math.floor(vim.o.lines * conf.height + 0.5)
	-- Fit the layout instead of asking the user to resize a map that has no keys for it: a
	-- complex split grows the canvas, and the min/max bounds still have the final say.
	if conf.fit and windows then
		local cols, rows = bands(windows)
		W = math.max(W, 3 * cols)
		H = math.max(H, rows)
	end
	W = math.min(math.max(W, conf.min_width), math.max(conf.min_width, conf.max_width))
	H = math.min(math.max(H, conf.min_height), math.max(conf.min_height, conf.max_height))
	return W, H
end

--- Open the map picker
---@param opts { panes?: table[], windows?: table[], items: table[], rail?: table[], cursor_pane?: string, active?: string, on_choose: fun(item: table|nil), on_switch?: fun() }
function M.select(opts)
	local items = opts.items or {}
	local rail = opts.rail or {}
	define_hl()

	-- Windows are the canvas' tabs: each one carries its own split layout. An adapter that
	-- knows a single window passes `panes`, which is the same thing with one tab.
	local windows = {}
	for i, w in ipairs(opts.windows or {}) do
		local panes = w.panes or {}
		if #panes > 0 then
			windows[#windows + 1] = {
				id = w.id or ("window-" .. i),
				label = w.label,
				panes = panes,
				cursor = w.cursor,
				active = w.active == true,
			}
		end
	end
	if #windows == 0 then
		local panes = opts.panes or {}
		if #panes == 0 then
			return false
		end
		windows[1] = { id = "window", panes = panes, cursor = opts.cursor_pane, active = true }
	end

	-- Letters are assigned once over the global candidate order and never reassigned: the
	-- same letter means the same agent on every tab. Re-assigning per tab would make a tab
	-- switch silently change who `a` sends to.
	for i, it in ipairs(items) do
		it.letter = LETTERS[i]
	end

	-- pane id → window, so an item knows which tab draws it
	local win_of_pane, pane_by_id = {}, {}
	for _, w in ipairs(windows) do
		for _, p in ipairs(w.panes) do
			win_of_pane[p.id] = w
			pane_by_id[p.id] = p
		end
	end

	for _, w in ipairs(windows) do
		w.by_pane, w.located = {}, {}
	end
	local located = {} -- global order, for the default selection
	for _, it in ipairs(items) do
		local w = it.pane_id and win_of_pane[it.pane_id]
		if w and not w.by_pane[it.pane_id] then
			w.by_pane[it.pane_id] = it
			w.located[#w.located + 1] = it
			located[#located + 1] = it
		end
	end

	-- Tab to open on: always my own window (the one nvim lives in), even when it draws no agent.
	-- The strip is what says where the agents are; jumping to another tab first would hide the
	-- one position the map is supposed to be anchored to.
	local start = 1
	if opts.active then
		for i, w in ipairs(windows) do
			if w.id == opts.active then
				start = i
			end
		end
	end

	-- A small hint map: about a quarter screen, grown to fit a dense layout. A tab strip is
	-- one extra row, so the layout keeps its rows instead of shrinking by one.
	local W, H = M.size(windows)
	local strip = #windows > 1
	if strip then
		H = math.min(H + 1, math.max(conf.min_height, conf.max_height))
	end
	-- One extra row for the rail. Bounded like the layout: the map never grows off screen.
	if #rail > 0 then
		H = math.min(H + 1, math.max(conf.min_height, conf.max_height))
	end

	-- The message area (above cmdheight) has a higher zindex than floating windows, so leftover messages can cover the map,
	-- showing up as a vertical line or garbled characters in the middle. Clear the message area before opening the window.
	pcall(vim.cmd, "silent! messages clear")
	pcall(api.nvim_echo, { { "" } }, false, {})

	local buf = api.nvim_create_buf(false, true)
	vim.bo[buf].bufhidden = "wipe"
	vim.bo[buf].swapfile = false
	-- Plugins that draw indent guides put a vertical line on the cursor line (mini.indentscope's symbol is │);
	-- it would cover the map and show up as an extra vertical line in every pane.
	vim.b[buf].miniindentscope_disable = true

	-- Selection is remembered per tab: switching away and back returns to the same cell instead
	-- of re-deriving it, so "2 then 1" is a round trip.
	local function nearest_to_cursor(w)
		local origin
		for _, p in ipairs(w.panes) do
			if p.id == (opts.cursor_pane or w.cursor) and p.rect then
				origin = p.rect
			end
		end
		if not origin then
			return w.located[1]
		end
		local ox, oy = origin[1] + origin[3] / 2, origin[2] + origin[4] / 2
		local best, best_d
		for _, it in ipairs(w.located) do
			local p = pane_by_id[it.pane_id]
			if p and p.rect then
				local dx = (p.rect[1] + p.rect[3] / 2) - ox
				local dy = (p.rect[2] + p.rect[4] / 2) - oy
				local d = dx * dx + dy * dy
				if not best_d or d < best_d then
					best, best_d = it, d
				end
			end
		end
		return best or w.located[1]
	end

	local sel_by_win = {}
	for i, w in ipairs(windows) do
		for _, it in ipairs(w.located) do
			if it.pane_id == opts.cursor_pane then
				sel_by_win[i] = it
			end
		end
	end
	sel_by_win[start] = sel_by_win[start] or nearest_to_cursor(windows[start])
	local tab = start
	local cur = windows[start]
	-- A map with nothing on the canvas still has agents: select the first rail entry so the
	-- highlight, <CR> and h/l have something to act on.
	local sel = sel_by_win[tab] or rail[1]

	local hit, tab_hit
	local win
	local notice -- "clipped N" once the layout cannot be drawn in cells; shown in row 1
	-- Center the floating window: use the UI's real size, not vim.o.lines. vim.o.lines includes the bottom cmdline row,
	-- and the editor area changes as the message area/cmdline height changes, so calculating from o.lines drifts.
	local function editor_size()
		local ui = api.nvim_list_uis()[1]
		if not ui then
			return vim.o.columns, vim.o.lines
		end
		return ui.width, ui.height - (vim.o.cmdheight or 1)
	end

	-- Re-place the window on every repaint: when cmdline/message area size changes, the floating window should not be pushed around.
	local function place()
		if not (win and api.nvim_win_is_valid(win)) then
			return
		end
		local cols, rows = editor_size()
		pcall(api.nvim_win_set_config, win, {
			relative = "editor",
			row = math.max(0, math.floor((rows - H) / 2)),
			col = math.max(0, math.floor((cols - W) / 2)),
		})
	end

	local frame = 0
	local tick = tonumber(opts.tick) or 0
	local timer

	local function repaint()
		local hdr
		if strip then
			local tabs = {}
			for i, w in ipairs(windows) do
				local busy = false
				for _, it in ipairs(w.located) do
					if it.busy then
						busy = true
						break
					end
				end
				tabs[i] = { n = i, label = w.label, busy = busy, active = i == tab }
			end
			hdr = { tabs = tabs }
		elseif notice then
			hdr = { notice = notice }
		end
		local painted = paint(cur.panes, cur.by_pane, W, H, sel, frame, hdr, rail)
		-- A layout too dense for the cells: say so once, instead of letting agents disappear
		-- silently. Costs one layout row, only when it actually happens.
		if not strip and not notice and painted.clipped > 0 then
			notice = ("clipped %d"):format(painted.clipped)
			painted = paint(cur.panes, cur.by_pane, W, H, sel, frame, { notice = notice }, rail)
		end
		hit, tab_hit = painted.hit, painted.tab_hit
		vim.bo[buf].modifiable = true
		api.nvim_buf_set_lines(buf, 0, -1, false, painted.lines)
		vim.bo[buf].modifiable = false
		place()
		api.nvim_buf_clear_namespace(buf, NS, 0, -1)
		for y, list in ipairs(painted.segs) do
			for _, seg in ipairs(list) do
				if seg[2] > seg[1] then
					pcall(api.nvim_buf_set_extmark, buf, NS, y - 1, seg[1], {
						end_col = seg[2],
						hl_group = seg[3],
						priority = 10,
					})
				end
			end
		end
	end

	repaint()

	local cols0, rows0 = editor_size()
	win = api.nvim_open_win(buf, true, {
		relative = "editor",
		row = math.max(0, math.floor((rows0 - H) / 2)),
		col = math.max(0, math.floor((cols0 - W) / 2)),
		width = W,
		height = H,
		style = "minimal",
		-- No border: the whole block is the map itself, so cells touch the screen directly (title depends on a border, so remove that too)
		border = "none",
		-- Keep autocmds such as WinEnter/BufWinEnter away from this window: some plugins inject
		-- number columns/indent guides/status columns, which would render as vertical lines or digits in the float.
		noautocmd = true,
	})
	-- Nothing in the floating window: number/fold/sign/status columns may be injected by other plugins (statuscol.nvim sets
	-- statuscolumn for every new window) and would render as a vertical line or extra digits in the float.
	vim.wo[win].wrap = false
	vim.wo[win].cursorline = false
	vim.wo[win].number = false
	vim.wo[win].relativenumber = false
	vim.wo[win].signcolumn = "no"
	vim.wo[win].foldcolumn = "0"
	vim.wo[win].foldenable = false
	vim.wo[win].statuscolumn = ""
	vim.wo[win].colorcolumn = ""
	vim.wo[win].list = false
	vim.wo[win].spell = false
	vim.wo[win].winbar = ""
	-- Cursor mapped to background = invisible cursor: this is a read-only canvas, and a cursor block would only look dirty.
	vim.wo[win].winhighlight = "Normal:AiMapBg,Cursor:AiMapBg,CursorIM:AiMapBg"
	-- The cursor moves between cells; if 'scrolloff' kicks in the floating window scrolls by itself (canvas width == window height,
	-- so scrolling has no empty lines and visually the whole map shifts up). Turn it off.
	vim.wo[win].scrolloff = 0
	vim.wo[win].sidescrolloff = 0
	api.nvim_set_current_win(win)

	local finished = false
	local function close(item, switch)
		if finished then
			return
		end
		finished = true
		if timer then
			timer:stop()
			if not timer:is_closing() then
				timer:close()
			end
			timer = nil
		end
		if api.nvim_win_is_valid(win) then
			api.nvim_win_close(win, true)
		end
		if api.nvim_buf_is_valid(buf) then
			pcall(api.nvim_buf_delete, buf, { force = true })
		end
		if switch then
			if opts.on_switch then
				opts.on_switch()
			end
			return
		end
		if opts.on_choose then
			opts.on_choose(item)
		end
	end

	--- Buffer line of a 1-based map row (the canvas holds one line per row).
	---@param y integer
	---@return string
	local function row_line(y)
		return api.nvim_buf_get_lines(buf, y - 1, y, false)[1] or ""
	end

	--- 0-based byte column of display cell `x` (1-based) on row `y`.
	--- The canvas mixes ASCII with multi-byte box-drawing/icon glyphs, so a display column
	--- is not a byte offset: cursor APIs work in bytes while `hit`/`owner` are in cells.
	---@param y integer
	---@param x integer
	---@return integer
	local function byte_col(y, x)
		local line = row_line(y)
		local used, byte = 0, 0
		for _, ch in ipairs(vim.fn.split(line, "\\zs")) do
			local w = vim.fn.strdisplaywidth(ch)
			if used + w > x - 1 then
				return byte
			end
			used = used + w
			byte = byte + #ch
		end
		return #line
	end

	--- 1-based display cell under byte column `byte` on row `y`.
	---@param y integer
	---@param byte integer
	---@return integer
	local function cell_col(y, byte)
		local line = row_line(y)
		return vim.fn.strdisplaywidth(line:sub(1, byte)) + 1
	end

	--- All cells of one candidate, row-major
	local function item_cells(item)
		local cells = {}
		for y, list in pairs(hit or {}) do
			for x, it in pairs(list) do
				if it == item then
					cells[#cells + 1] = { y, x }
				end
			end
		end
		table.sort(cells, function(a, b)
			if a[1] ~= b[1] then
				return a[1] < b[1]
			end
			return a[2] < b[2]
		end)
		return cells
	end

	local function put(cell)
		if not cell then
			return false
		end
		pcall(api.nvim_win_set_cursor, win, { cell[1], byte_col(cell[1], cell[2]) })
		return true
	end

	local function middle(cells)
		return cells[math.floor((#cells + 1) / 2)]
	end

	local function move_to(item)
		-- Land in the middle of the cell rather than the "first cell": cursor position stays stable when moving back and forth
		local cells = item_cells(item)
		if #cells == 0 then
			return false
		end
		return put(middle(cells))
	end

	--- Land on the cell of `item` closest to where the cursor already is.
	--
	-- This is what keeps directional movement from feeling like a teleport: the old fallback always
	-- chose the row-major middle cell of the target, so moving down into a tall pane landed on its
	-- center row no matter which row you came from. Landing next to the cursor reads as "slide the
	-- highlight" instead.
	local function move_near(item)
		local cells = item_cells(item)
		if #cells == 0 then
			return false
		end
		local ok, pos = pcall(api.nvim_win_get_cursor, win)
		if not (ok and pos) then
			return put(middle(cells))
		end
		local cy, cx = pos[1], cell_col(pos[1], pos[2])
		local best, best_d
		for _, cell in ipairs(cells) do
			local d = math.abs(cell[1] - cy) + math.abs(cell[2] - cx)
			if not best_d or d < best_d then
				best, best_d = cell, d
			end
		end
		return put(best)
	end

	--- Land the cursor inside the tab being drawn: the selected agent's cell, or the middle of the
	--- biggest pane when the tab has no agent at all. A tab without agents must still read as a
	--- complete map of its layout, so the highlight sits somewhere inside the panes rather than
	--- staying on the strip row.
	local function land()
		if sel and move_to(sel) then
			return true
		end
		local yoff = strip and 1 or 0
		local best, best_area
		for _, p in ipairs(cur.panes) do
			if p.rect then
				local area = p.rect[3] * p.rect[4]
				local float = p.kind == "floating"
				-- Tiled pans win over floating ones: a float usually covers the middle of its host, so
				-- centering on it would hide the pane layout on first sight.
				if not best or (best.float and not float) or (best.float == float and area > best_area) then
					best, best_area = { rect = p.rect, float = float }, area
				end
			end
		end
		if not best then
			return false
		end
		local x0, y0, x1, y1 = cells_of(best.rect, W, H - yoff)
		y0, y1 = y0 + yoff, y1 + yoff
		return put({ math.floor((y0 + y1) / 2), math.floor((x0 + x1) / 2) })
	end

	--- Switch the drawn tab: digits do this and nothing else, so a number can never send to an agent.
	---@param i integer
	---@return boolean switched
	local function switch_tab(i)
		if not windows[i] or i == tab then
			return false
		end
		sel_by_win[tab] = sel
		tab = i
		cur = windows[i]
		sel = sel_by_win[tab] or nearest_to_cursor(cur) or rail[1]
		sel_by_win[tab] = sel
		-- Repaint first: `hit` belongs to the tab being drawn, and move_to reads it.
		repaint()
		land()
		return true
	end

	land()

	-- Current cell (the cursor is invisible, so this is expressed by highlight only): not counted when the cell has no candidate
	api.nvim_create_autocmd("VimResized", {
		group = api.nvim_create_augroup("AiMapPlace", { clear = true }),
		callback = place,
	})

	local function at_current()
		local pos = api.nvim_win_get_cursor(win)
		local list = hit and hit[pos[1]]
		return list and list[cell_col(pos[1], pos[2])] or nil
	end

	local function current_pane()
		local item = at_current()
		local pane = item and pane_by_id[item.pane_id]
		-- A pane of another tab cannot be the one the cursor sits on: `hit` is the drawn tab only,
		-- so this can only mismatch while a repaint is pending.
		return pane
	end

	-- Walk by screen: step outward cell by cell from the cursor cell; the first other pane encountered is the on-screen neighbour.
	-- This lets a floating pane and the pane underneath cross back and forth (when computing "who is next to me" from rects, a floating
	-- pane's edges are all inside the pane it covers, so the two cannot see each other and you cannot get back).
	---@return table|nil item, integer|nil y, integer|nil x first cell crossed into the other pane
	local function walk(dir)
		local dy = (dir == "j" and 1) or (dir == "k" and -1) or 0
		local dx = (dir == "l" and 1) or (dir == "h" and -1) or 0
		local pos = api.nvim_win_get_cursor(win)
		local y, x = pos[1], cell_col(pos[1], pos[2])
		local from = hit and hit[y] and hit[y][x]
		while true do
			y, x = y + dy, x + dx
			if y < 1 or y > H or x < 1 or x > W then
				return nil
			end
			local item = hit and hit[y] and hit[y][x]
			if item and item ~= from then
				return item, y, x
			end
		end
	end

	local function map(lhs, fn, desc)
		vim.keymap.set("n", lhs, fn, { buffer = buf, nowait = true, silent = true, desc = desc })
	end

	-- Mouse: click a tab on the strip to switch, or a cell to select it directly
	map("<LeftMouse>", function()
		local ok, pos = pcall(vim.fn.getmousepos)
		if not (ok and pos and pos.winid == win) then
			return
		end
		local col = pos.wincol or pos.column
		if tab_hit and tab_hit[col] then
			switch_tab(tab_hit[col])
			return
		end
		local list = hit and hit[pos.line]
		local item = list and (list[col] or list[pos.column])
		if item then
			close(item)
		end
	end, "Click a tab or a cell")
	map("<CR>", function()
		local item = at_current()
		if item then
			close(item)
		end
	end, "Select current cell")
	map("<Tab>", function()
		close(nil, true)
	end, "Switch to list picker")
	map("q", function()
		close(nil)
	end, "Cancel")
	map("<Esc>", function()
		close(nil)
	end, "Cancel")

	-- h/j/k/l: move the highlight to an adjacent cell (does not send; <CR> confirms)
	for _, dir in ipairs({ "h", "j", "k", "l" }) do
		map(dir, function()
			-- Walk by screen first; when that leaves the canvas (full-height pane moving up/down), fall back to rect neighbours
			local item, y, x = walk(dir)
			local exact = y ~= nil
			if not item then
				local pane = neighbour(cur.panes, current_pane(), dir)
				item = pane and cur.by_pane[pane.id]
			end
			if item then
				sel = item
				sel_by_win[tab] = item
				if exact then
					pcall(api.nvim_win_set_cursor, win, { y, byte_col(y, x) })
				else
					-- Leaving the canvas: land on the target's cell nearest the cursor, not its center
					move_near(item)
				end
				repaint()
			end
		end, "Move " .. dir)
	end
	for _, it in ipairs(items) do
		if it.letter then
			local letter = it.letter
			for _, lhs in ipairs({ letter, letter:upper() }) do
				map(lhs, function()
					close(it)
				end, "Choose " .. letter)
			end
		end
	end
	-- Digits switch the drawn window (tab). They never pick an agent: a number whose tab is
	-- the current one does nothing, which is exactly the "I am already here" signal.
	for i = 1, 9 do
		map(tostring(i), function()
			switch_tab(i)
		end, "Tab " .. i)
	end

	-- Animation: the map is callback-driven (no blocking read loop), so a plain uv timer repaints it.
	-- Only started when someone asked for it (opts.tick) — a static map costs nothing.
	if tick > 0 then
		timer = vim.uv.new_timer()
		timer:start(
			tick,
			tick,
			vim.schedule_wrap(function()
				if finished or not api.nvim_win_is_valid(win) then
					return
				end
				frame = frame + 1
				repaint()
			end)
		)
	end

	-- Read-only canvas: does not follow the cursor, no CursorMoved repaint, content stays stable
	local group = api.nvim_create_augroup("AiMapSel" .. buf, { clear = true })
	api.nvim_create_autocmd("BufWipeout", {
		group = group,
		buffer = buf,
		callback = function()
			finished = true
			if timer then
				timer:stop()
				timer:close()
				timer = nil
			end
			pcall(api.nvim_del_augroup_by_id, group)
		end,
	})
end

return M
