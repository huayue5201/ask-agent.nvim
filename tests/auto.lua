-- Headless: nvim --headless --clean -l tests/auto.lua
-- Default backend "auto": zero-config sends pick the first usable backend with a
-- target under the matching policy, and built-in terminal agents are registered.
vim.opt.runtimepath:prepend(".")

local ask = require("ask_agent")
local ask_backends = require("ask_agent.backends")

local sent = {}
local function backend(id, cwd)
	return {
		id = id,
		label = id,
		targets = function()
			return { { id = id .. "-1", label = id, cwd = cwd } }
		end,
		send = function(t, text)
			sent[#sent + 1] = { backend = id, id = t.id, text = text }
			return true
		end,
	}
end

local here = vim.fn.getcwd()
local other = vim.fn.tempname()

ask.setup({
	bridge = false,
	persist = false,
	state_interval = 60000,
	snapshots = false,
	changes = false,
	integrations = false,
	extra = {
		backend("elsewhere", other),
		backend("here", here),
	},
})
local isolate = dofile(here .. "/tests/helpers/isolate.lua")
isolate.only({ elsewhere = true, here = true })

assert(ask.current() == "auto", "default backend is auto, got " .. tostring(ask.current()))
for _, id in ipairs({ "pi", "deck", "claude", "codex", "opencode", "gemini", "aider", "crush" }) do
	assert(ask_backends.get(id), "built-in backend registered: " .. id)
end

-- The first project-mismatched backend must not shadow a good exact-cwd target.
local ok, err = ask.send("hello")
assert(ok, "send succeeded: " .. tostring(err))
assert(#sent == 1 and sent[1].backend == "here", "auto picked the exact-cwd backend: " .. vim.inspect(sent))

-- targets() with auto aggregates every available backend and tags each target.
local all = ask.targets()
local seen = {}
for _, t in ipairs(all) do
	seen[t.backend .. ":" .. t.id] = true
end
assert(seen["elsewhere:elsewhere-1"] and seen["here:here-1"], "aggregated targets: " .. vim.inspect(seen))

-- Explicit "auto" is accepted by use() and ask({ backend = "auto" }).
assert(ask.use("auto"), "use('auto') works")
assert(ask.use("nope") == false, "unknown backend still refused")
sent = {}
assert(ask.send("again"), "send with auto works")
assert(#sent == 1 and sent[1].backend == "here", "still picks exact cwd")

print("AUTO OK")
