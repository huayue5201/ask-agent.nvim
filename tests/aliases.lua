-- Headless: nvim --headless --clean -l tests/aliases.lua
-- Names belong to one running instance; they never survive an exit/restart.
vim.opt.runtimepath:prepend(".")

local aliases = require("ask_agent.aliases")
local file = "/tmp/ask-agent-aliases-test.json"
vim.fn.delete(file)
aliases.setup({ file = file })

local dir = vim.fn.tempname()
vim.fn.mkdir(dir, "p")

-- Ids are pids for pi, so liveness can be checked; the "dead" pid is unused.
local live = tostring(vim.uv.os_getpid())
local dead = "999999"
local other_pid = "999998"

local a = { id = live, ts = 100, cwd = dir, backend = "pi" }
local b = { id = dead, ts = 200, cwd = dir, backend = "pi" }
local c = { id = other_pid, ts = 300, cwd = dir, backend = "pi" }

assert(aliases.get(a, "pi") == nil, "no name yet")
assert(aliases.default_name({ id = "9", label = "pid 123", cwd = dir }) == vim.fn.fnamemodify(dir, ":t"))
assert(aliases.default_name({ label = "pid 9", cwd = "/" }) == "pid 9", "no directory, keep the label")
assert(aliases.default_name({ title = "reviewer", cwd = "/tmp" }) == "reviewer", "a title is the best default")
assert(
	aliases.default_name({ title = "my  agent\nname", cwd = "/tmp" }) == "my agent name",
	"a title is folded to one line"
)
local long = aliases.default_name({ title = string.rep("x", 80), cwd = "/tmp" })
assert(
	vim.fn.strdisplaywidth(long) <= 32 and long:sub(-3) == "\u{2026}",
	"a runaway title is shortened, not pasted whole"
)

assert(aliases.set(a, "pi", "api"), "write")
assert(aliases.set(a, "pi", "  api\nworker  "), "write a messy name")
assert(aliases.get(a, "pi") == "api worker", "stored names are folded to one line")
assert(aliases.set(a, "pi", "api"), "rewrite a clean name")
assert(aliases.get(a, "pi") == "api", "exact name")
assert(aliases.get(b, "pi") == nil, "a dead process has no name")

-- a restart (new pid or new start time) never inherits a name
local restarted = { id = other_pid, ts = 401, cwd = dir, backend = "pi" }
assert(aliases.get(restarted, "pi") == nil, "a new process starts unnamed")
aliases.set(a, "pi", "same pid new start")
local new_ts = { id = live, ts = 101, cwd = dir, backend = "pi" }
assert(aliases.get(new_ts, "pi") == nil, "a changed start time is a new instance")
aliases.set(a, "pi", "api")

-- old directory slots from v2 are ignored, not inherited
local old_store = "/tmp/ask-agent-aliases-oldslots.json"
vim.fn.delete(old_store)
vim.fn.writefile({
	vim.json.encode({
		version = 2,
		exact = {
			["pi|" .. live] = { name = "mine", ts = "100", cwd = dir, backend = "pi" },
		},
		groups = {
			["pi|" .. (vim.uv.fs_realpath(dir) or dir)] = {
				{ name = "ghost", id = dead, ts = "10" },
			},
		},
	}),
}, old_store)
aliases.setup({ file = old_store })
local old_peer = { id = "999997", ts = 402, cwd = dir, backend = "pi" }
assert(aliases.get(old_peer, "pi") == nil, "a directory slot is never inherited")
assert(aliases.get(a, "pi") == "mine", "live exact name still works")
aliases.setup({ file = file })

assert(aliases.clear(a, "pi"), "clear")
assert(aliases.get(a, "pi") == nil, "cleared")
assert(aliases.set(a, "pi", "api"), "restore")

-- backend is part of the identity
local tmux = { id = live, ts = 100, cwd = dir, backend = "tmux" }
assert(aliases.get(tmux, "tmux") == nil, "backend is part of the identity")

-- persistence and legacy v1 readability
aliases.setup({ file = file })
assert(aliases.get(a, "pi") == "api", "persisted")
local legacy = "/tmp/ask-agent-aliases-legacy.json"
vim.fn.writefile({ vim.json.encode({ [live] = { name = "old name", ts = "7", cwd = dir } }) }, legacy)
aliases.setup({ file = legacy })
assert(aliases.get({ id = live, ts = "7", cwd = dir }, "pi") == "old name", "v1 file")
vim.fn.delete(legacy)
aliases.setup({ file = file })

-- cleanup drops dead entries, keeps live
local clean = "/tmp/ask-agent-aliases-clean.json"
vim.fn.writefile({
	vim.json.encode({
		version = 3,
		exact = {
			["pi|" .. live] = { name = "live", ts = "100", cwd = dir, backend = "pi" },
			["pi|" .. dead] = { name = "dead", ts = "100", cwd = dir, backend = "pi" },
		},
	}),
}, clean)
aliases.setup({ file = clean })
local cleaned = aliases.cleanup()
local after = aliases.all()
assert(after.exact["pi|" .. live] ~= nil, "live exact kept")
assert(after.exact["pi|" .. dead] == nil, "dead exact removed")
assert(cleaned == 1, "cleanup removed dead entry, got " .. cleaned)

-- prune drops ids not in the live set
assert(aliases.prune({}) == 1, "prune removes owners missing from the live set")
vim.fn.delete(clean)
vim.fn.delete(old_store)
vim.fn.delete(file)
vim.fn.delete(dir, "rf")

print("ALIASES OK")
