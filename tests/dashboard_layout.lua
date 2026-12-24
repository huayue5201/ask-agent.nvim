-- Headless: nvim --headless --clean -l tests/dashboard_layout.lua
-- The panel is a table: a rail, group headings and columns. Layout is easy to
-- break and hard to review by eye, so each width tier is pinned to a snapshot.
vim.opt.runtimepath:prepend(".")

local backends = require("ask_agent.backends")
local state = require("ask_agent.state")
local queue = require("ask_agent.queue")
local dashboard = require("ask_agent.dashboard")
local aliases = require("ask_agent.aliases")

aliases.setup({ file = "/tmp/ask-agent-layout-aliases.json" })
vim.fn.delete("/tmp/ask-agent-layout-aliases.json")
state.notify = false
state.persist = false

local targets = {
	{ id = "a", cwd = "/tmp/layout-a", label = "reviewer" },
	{ id = "b", cwd = "/tmp/layout-b", label = "worker" },
	{ id = "c", cwd = "/tmp/layout-c", label = "explorer" },
	{ id = "d", cwd = "/tmp/layout-d", label = "archivist" },
	{ id = "e", cwd = "/tmp/layout-e", label = "ghost" },
}
backends.register({
	id = "fake",
	label = "Fake",
	targets = function()
		return targets
	end,
	probe = function(t)
		if t.id == "a" then
			return {
				running = true,
				state = "blocked",
				kind = "permission",
				meta = {
					model = "anthropic/claude-sonnet-4-5",
					tokens = { input = 12000, output = 800, cache_read = 300, cache_write = 0 },
					cost = 0.42,
				},
			}
		end
		if t.id == "b" then
			return {
				running = true,
				state = "working",
				msg = "busy",
				meta = {
					model = "openai/gpt-5",
					tokens = { input = 500, output = 200, cache_read = 0, cache_write = 0 },
					cost = 0.015,
				},
			}
		end
		if t.id == "e" then
			return { running = false, state = "gone" }
		end
		return { running = true, state = "idle", msg = "idle" }
	end,
	available = function()
		return true
	end,
	send = function()
		return true
	end,
})

local buf = vim.api.nvim_get_current_buf()
local function anchor(path, line)
	return { buf = buf, path = path, line = line, cwd = "/tmp" }
end

state.dispatch("fake", "a", "port the parser to the new AST", { anchor = anchor("parser.lua", 41) })
state.dispatch("fake", "b", "run the test suite", { anchor = anchor("tests/run.lua", 22) })
queue.add({ buf = buf, line = 1, col = 1, path = "x.lua" }, "explain the rex protocol")
queue.route(1, { backend = "fake", id = "b", name = "worker" })
state.dispatch("fake", "d", "update the docs for the new flag", { anchor = anchor("doc/api.txt", 120) })
state.refresh()
-- a finished turn keeps its row, but stops shouting
local d = state.get("fake:d")
d.tasks[1].status, d.tasks[1].finish = "done", d.tasks[1].ts + 65000

local function render(width)
	if vim.api.nvim_win_is_valid(0) and vim.bo[vim.api.nvim_get_current_buf()].filetype == "ask-agent-dashboard" then
		pcall(vim.api.nvim_win_close, 0, true)
	end
	dashboard.open(nil, { width = width })
	vim.wait(20)
	return vim.api.nvim_buf_get_lines(0, 0, -1, false)
end

local expected = {
  [62] = {
    "NEEDS YOU  1",
    "▌ ▾ ⚠ reviewer (1)               perm                      0s",
    "▌ │ 󰉋 /tmp/layout-a",
    "▌ │ 󰒋 fake · 󰧑 anthropic/claude-sonnet-4-5 · 󰄉 $0.42",
    "▌ └─ ⠋ port the parser to the ne… sent      parser.lua:41  0s",
    "",
    "WORKING  1",
    "▌ ▾ ⠋ worker (2)                 busy                      0s",
    "▌ │ 󰉋 /tmp/layout-b",
    "▌ │ 󰒋 fake · 󰧑 openai/gpt-5 · 󰏫 500↑ 200↓ · 󰄉 $0.01",
    "▌ ├─ ⠋ run the test suite         sent      run.lua:22     0s",
    "▌ └─ ◐ explain the rex protocol   queued      x.lua:1",
    "",
    "IDLE & DONE  2",
    "▌ ▾ ● archivist (1)              idle                      0s",
    "▌ │ 󰉋 /tmp/layout-d",
    "▌ │ 󰒋 fake",
    "▌ └─ ✓ update the docs for the n… done      api.txt:120    1m",
    "▌ · ● explorer                   idle                      0s",
    "▌   󰉋 /tmp/layout-c",
    "▌   󰒋 fake",
  },
  [40] = {
    "▾ ⚠ reviewer (1)          perm       0s",
    "│ 󰉋 /tmp/layout-a",
    "│ 󰒋 · 󰧑 anthropic/claude-sonnet-4-5 · …",
    "└─ ⠋ port the parser to t… sent      0s",
    "▾ ⠋ worker (2)            busy       0s",
    "│ 󰉋 /tmp/layout-b",
    "│ 󰒋 fake · 󰧑 openai/gpt-5 · 󰄉 $0.01",
    "├─ ⠋ run the test suite    sent      0s",
    "└─ ◐ explain the rex prot… queued",
    "▾ ● archivist (1)         idle       0s",
    "│ 󰉋 /tmp/layout-d",
    "│ 󰒋 fake",
    "└─ ✓ update the docs for … done      1m",
    "· ● explorer              idle       0s",
    "  󰉋 /tmp/layout-c",
    "  󰒋 fake",
  },
  [26] = {
    "▾ ⚠ review… perm       0s",
    "│ 󰉋 /tmp/layout-a",
    "│ 󰒋 · 󰧑 anthropic/claude…",
    "└─ ⠋ port t… sent      0s",
    "▾ ⠋ worker… busy       0s",
    "│ 󰉋 /tmp/layout-b",
    "│ 󰒋 · 󰧑 openai/gpt-5 · 󰄉…",
    "├─ ⠋ run th… sent      0s",
    "└─ ◐ explai… queued",
    "▾ ● archiv… idle       0s",
    "│ 󰉋 /tmp/layout-d",
    "│ 󰒋 fake",
    "└─ ✓ update… done      1m",
    "· ● explor… idle       0s",
    "  󰉋 /tmp/layout-c",
    "  󰒋 fake",
  },
}

if os.getenv("DUMP") then
	for _, width in ipairs({ 62, 40, 26 }) do
		print(("  [%d] = {"):format(width))
		for _, l in ipairs(render(width)) do
			print(("    %q,"):format(l))
		end
		print("  },")
	end
	os.exit(0)
end

for _, width in ipairs({ 62, 40, 26 }) do
	local lines = render(width)
	local want = expected[width]
	assert(#lines == #want, ("width %d: %d rows, snapshot has %d"):format(width, #lines, #want))
	for i, line in ipairs(lines) do
		assert(line == want[i], ("width %d row %d:\n  got  %q\n  want %q"):format(width, i, line, want[i]))
		assert(vim.fn.strdisplaywidth(line) <= width, "row wider than the sidebar: " .. line)
	end
end

assert(state.get("fake:e") == nil, "a stopped agent is removed from the state layer")
assert(not table.concat(render(62), "\n"):find("ghost", 1, true), "a stopped agent leaves the panel")

print("DASHBOARD LAYOUT OK")
