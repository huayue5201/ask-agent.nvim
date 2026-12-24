-- Headless: nvim --headless --clean -l tests/integrations.lua
-- Companion deployment: idempotent symlinks, conflict safety, Claude settings merge.
vim.opt.runtimepath:prepend(".")
local integ = require("ask_agent.integrations")

local function mk(path)
	vim.fn.mkdir(path, "p")
	return path
end

local function read(path)
	return table.concat(vim.fn.readfile(path), "\n")
end

local function write(path, content)
	vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
	vim.fn.writefile({ content }, path, "b")
end

local root = mk(vim.fn.tempname())
local home = mk(root .. "/home")
mk(home .. "/.pi/agent")
mk(home .. "/.claude")
write(
	home .. "/.claude/settings.json",
	[[{"theme":"dark","hooks":{"Stop":[{"hooks":[{"type":"command","command":"echo existing"}]}]}}]]
)

integ.setup({ home = home, auto_install = true, pi = true, claude = true })
local statuses = integ.statuses()
local by = {}
for _, s in ipairs(statuses) do
	by[s.id] = s
end
assert(by.pi and by.pi.state == "installed", "pi extension installed: " .. vim.inspect(by.pi))
assert(by.claude and by.claude.state == "installed", "claude hook installed: " .. vim.inspect(by.claude))

local link = home .. "/.pi/agent/extensions/nvim-context.ts"
local target = vim.uv.fs_readlink(link)
assert(
	target and target:find("extensions/nvim%-context%.ts$"),
	"pi symlink points at the bundled extension: " .. tostring(target)
)
assert(vim.uv.fs_readlink(home .. "/.claude/ask-agent-state.sh"), "claude hook symlink created")

local settings = vim.json.decode(read(home .. "/.claude/settings.json"))
assert(settings.theme == "dark", "unrelated settings preserved")
assert(#settings.hooks.Stop == 2, "existing Stop hook kept next to ours: " .. #settings.hooks.Stop)
for _, ev in ipairs({ "UserPromptSubmit", "SessionStart", "SessionEnd" }) do
	assert(#settings.hooks[ev] == 1, "one hook group for " .. ev .. ": " .. #(settings.hooks[ev] or {}))
end
assert(#settings.hooks.Stop == 2, "existing Stop hook plus ours")
assert(vim.uv.fs_stat(home .. "/.claude/settings.json.ask-agent.bak"), "settings backup written")

-- Idempotent: second pass changes nothing and reports ok, no duplicate hooks.
local statuses2, changed2 = integ.sync()
assert(changed2 == false, "second sync changes nothing")
for _, s in ipairs(statuses2) do
	assert(s.state == "ok", s.id .. " is ok after second pass: " .. s.state)
end
local again = vim.json.decode(read(home .. "/.claude/settings.json"))
for _, ev in ipairs({ "UserPromptSubmit", "SessionStart", "SessionEnd" }) do
	assert(#again.hooks[ev] == 1, "no duplicate hook for " .. ev)
end
assert(#again.hooks.Stop == 2, "no duplicate Stop hook added")

-- Conflict: a user-owned extension file is never overwritten.
local home2 = mk(root .. "/home2")
mk(home2 .. "/.pi/agent/extensions")
write(home2 .. "/.pi/agent/extensions/nvim-context.ts", "-- mine\n")
integ.setup({ home = home2, claude = false })
local c = integ.statuses()[1]
assert(c.state == "conflict", "existing file reported conflict: " .. vim.inspect(c))
assert(read(home2 .. "/.pi/agent/extensions/nvim-context.ts"):find("%-%- mine"), "user file untouched")

-- Invalid Claude settings stay untouched.
local home3 = mk(root .. "/home3")
mk(home3 .. "/.claude")
write(home3 .. "/.claude/settings.json", "{not json")
integ.setup({ home = home3, pi = false })
local bad = integ.statuses()[1]
assert(bad.state == "conflict", "invalid settings reported conflict: " .. vim.inspect(bad))
assert(read(home3 .. "/.claude/settings.json") == "{not json", "invalid settings untouched")

-- Disabled: nothing written.
local home4 = mk(root .. "/home4")
mk(home4 .. "/.pi/agent")
integ.setup({ enabled = false, home = home4 })
assert(#integ.statuses() == 0, "disabled integration installs nothing")
assert(vim.uv.fs_stat(home4 .. "/.pi/agent/extensions/nvim-context.ts") == nil, "no extension when disabled")

print("INTEGRATIONS OK")
