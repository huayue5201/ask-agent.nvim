-- Headless: nvim --headless --clean -l tests/health.lua
-- :checkhealth ask_agent must be able to inspect every registered backend. It used to
-- walk backends.list(), which returns descriptors ({id, label, available, reason}), and
-- then call mod.targets() on them -- every backend was reported as broken.
vim.opt.runtimepath:prepend(".")
local ask = require("ask_agent")
ask.setup({
	bridge = false,
	persist = false,
	state_interval = 60000,
	snapshots = false,
	default = "fake",
	extra = {
		{
			id = "fake",
			label = "fake",
			targets = function()
				return { { id = "a", cwd = "/tmp", label = "A" } }
			end,
			send = function()
				return true
			end,
		},
	},
})

local lines = {}
local saved = {}
for _, name in ipairs({ "start", "ok", "warn", "info", "error" }) do
	saved[name] = vim.health[name]
	vim.health[name] = function(msg)
		lines[#lines + 1] = name .. ": " .. tostring(msg)
	end
end
require("ask_agent.health").check()
for name, fn in pairs(saved) do
	vim.health[name] = fn
end

local out = table.concat(lines, "\n")
assert(out:find("ok: backend fake: 1 instance", 1, true), "a backend with targets is reported ok, got:\n" .. out)
assert(not out:find("targets() failed", 1, true), "checkhealth must not call targets() on a descriptor, got:\n" .. out)
assert(out:find("snapshots", 1, true), "snapshot line rendered")
print("HEALTH OK")
