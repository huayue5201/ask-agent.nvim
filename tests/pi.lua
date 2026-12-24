-- tests/pi.lua — registry scanning, including the instances whose registry file is gone
-- Run from the repo root: nvim --headless --clean -l tests/pi.lua
vim.opt.runtimepath:prepend(vim.fn.getcwd())

local cache = vim.fn.tempname() .. "-xdg"
local dir = vim.fs.joinpath(cache, "pi-agent", "ask")
vim.fn.mkdir(dir, "p")
vim.env.XDG_CACHE_HOME = cache

local pi = require("ask_agent.backends.pi")

local function write(name, body)
	local f = assert(io.open(vim.fs.joinpath(dir, name), "w"))
	f:write(body)
	f:close()
end

local function ids(targets)
	local out = {}
	for _, t in ipairs(targets) do
		out[#out + 1] = t.id
	end
	table.sort(out)
	return table.concat(out, ",")
end

local pid = vim.uv.os_getpid()

-- 1) A live socket with no registry file at all: the instance still answers, so it must
--    still be listed (this is the "the file was deleted" case: the picker used to drop it).
write(pid .. ".sock", "")
local live = pi.targets()
assert(#live == 1, ("socket without registry should be listed, got %d"):format(#live))
assert(live[1].id == tostring(pid), live[1].id)
assert(live[1].registry_missing == true)
assert(live[1].sock == vim.fs.joinpath(dir, pid .. ".sock"))
assert(live[1].busy == false and live[1].embedded == false)

-- 2) It is sendable: probe finds the process and the socket
local st = pi.probe(live[1])
assert(st.running == true, vim.inspect(st))

-- 3) Once the registry is back, the entry is taken from the file and not listed twice
write(
	pid .. ".json",
	vim.json.encode({
		pid = pid,
		sock = vim.fs.joinpath(dir, pid .. ".sock"),
		cwd = "/tmp/the-project",
		ts = 42,
		embedded = false,
		busy = true,
		rex = { block = "block:x", session = "session:y" },
	})
)
live = pi.targets()
assert(#live == 1, ("registry + socket is one instance, got %d"):format(#live))
assert(live[1].registry_missing == nil, "a readable registry wins")
assert(live[1].cwd == "/tmp/the-project", tostring(live[1].cwd))
assert(live[1].busy == true, "busy is read from the registry")
assert(live[1].rex and live[1].rex.block == "block:x", "rex is carried through")

-- 4) A half-written registry (a crash between write and rename) keeps the instance visible
write(pid .. ".json", "{")
live = pi.targets()
assert(#live == 1, ("a broken registry must not hide the instance, got %d"):format(#live))
assert(live[1].registry_missing == true)

-- 5) A socket whose process is gone is not listed as live
local dead_pid = 4194000 -- above the usual pid_max; never our own
write(dead_pid .. ".sock", "")
assert(ids(pi.targets()) == tostring(pid), ids(pi.targets()))

-- 6) Dead registry entries are still offered as stale, never as live
write("dead.json", vim.json.encode({ pid = dead_pid + 1, sock = "/tmp/nope.sock", cwd = "/tmp", ts = 7 }))
assert(ids(pi.targets()) == tostring(pid), ids(pi.targets()))
local stale = pi.stale_targets()
assert(#stale >= 1, "the exited instance is still listed as stale")
assert(stale[1].id ~= tostring(pid), "our live instance is never stale")

-- 7) A blocking ctx.ui dialog (pi's `ui_prompt_start`) must read as blocked, not busy:
--    that is how "the agent asks which plan to take" becomes visible to nvim at all.
local function reg(fields)
	local body = {
		pid = pid,
		sock = vim.fs.joinpath(dir, pid .. ".sock"),
		cwd = "/tmp/the-project",
		ts = 43,
	}
	for k, v in pairs(fields) do
		body[k] = v
	end
	write(pid .. ".json", vim.json.encode(body))
	return pi.targets()[1]
end

local t = reg({ busy = true, waiting = { kind = "select", title = "Which plan?", since = 1 } })
local w = pi.probe(t)
assert(w.running == true and w.state == "blocked", vim.inspect(w))
assert(w.kind == "question" and w.msg == "Which plan?", vim.inspect(w))

-- a confirm gates the work itself (project trust fires before the turn, busy false)
t = reg({ busy = false, waiting = { kind = "confirm", title = "Trust this project?" } })
w = pi.probe(t)
assert(w.state == "blocked" and w.kind == "permission", vim.inspect(w))

-- the user's own picker while idle (/model, /sessions) is not "waiting for you"
t = reg({ busy = false, waiting = { kind = "select", title = "Choose model" } })
w = pi.probe(t)
assert(w.state == nil and w.busy == nil, vim.inspect(w))

-- dialog closed again: plain busy, no state
t = reg({ busy = true })
w = pi.probe(t)
assert(w.busy == true and w.state == nil, vim.inspect(w))

-- a malformed waiting block must not fake a blocked state
t = reg({ busy = false, waiting = "yes" })
assert(pi.probe(t).state == nil, "bad waiting must be ignored")

-- registry model/usage becomes the meta the sidebar renders
t = reg({
	busy = false,
	model = "anthropic/claude-sonnet-4-5",
	provider = "anthropic",
	usage = { input = 12000, output = 800, cache_read = 300, cache_write = 0, cost = 0.42 },
})
w = pi.probe(t)
assert(w.meta and w.meta.model == "anthropic/claude-sonnet-4-5", vim.inspect(w.meta))
assert(w.meta.tokens.input == 12000 and w.meta.tokens.output == 800, vim.inspect(w.meta))
assert(w.meta.tokens.cache_read == 300 and w.meta.cost == 0.42, vim.inspect(w.meta))
-- old registries without those fields stay nil (the sidebar shows its fallback)
t = reg({ busy = false })
assert(pi.probe(t).meta == nil, "no meta without fields")

print("PI OK")
