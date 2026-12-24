-- Headless: nvim --headless --clean -l tests/notify.lua
-- Every agent state must reach the user as a notification, with the copy, level
-- and bell the user configured for it.
vim.opt.runtimepath:prepend(".")
vim.o.belloff = ""

-- ask_agent.state keeps the module it loaded, so stub it before the state layer.
local sent = {}
package.loaded["ask_agent.notify"] = {
	notify = function(msg, level, opts)
		sent[#sent + 1] = { msg = msg, level = level, sound = opts and opts.sound }
	end,
	ring = function() end,
}

local backends = require("ask_agent.backends")
local state = require("ask_agent.state")

state.notify = true
state.persist = false

local probe = { running = true, state = "idle" }
local mod = {
	id = "fake",
	label = "Fake",
	targets = function()
		return { { id = "a", cwd = "/tmp", label = "A" } }
	end,
	probe = function()
		return probe
	end,
	available = function()
		return true
	end,
	send = function()
		return true
	end,
}
backends.register(mod)

---Move the single agent to `st` and return the notification it produced (if any).
---@param st table
---@return table|nil
local function move(st)
	probe = vim.tbl_extend("force", { running = st.running ~= false }, st)
	local before = #sent
	state.refresh()
	return #sent > before and sent[#sent] or nil
end

local key = "fake:a"
state.refresh()
assert(state.get(key).state == "idle", "first sighting is idle")
assert(#sent == 0, "the first sighting is silent")

----------------------------------------------------------------------
-- every state notifies
----------------------------------------------------------------------
local seen = {}
local function check(st, want_state, want_msg, want_level, want_sound)
	local got = move(st)
	assert(got, ("%s notifies"):format(want_state))
	assert(got.msg:find(want_msg, 1, true), ("%s text: %s"):format(want_state, got.msg))
	assert(got.level == want_level, ("%s level"):format(want_state))
	assert(got.sound == want_sound, ("%s bell"):format(want_state))
	assert(state.get(key).state == want_state, ("%s applied"):format(want_state))
	seen[want_state] = true
end

move({ state = "working" })
assert(#sent == 0, "working is silent")
check({ state = "done", msg = "tests pass" }, "done", "[fake] A finished: tests pass", vim.log.levels.INFO, true)
move({ state = "working" })
check({ state = "blocked", kind = "permission" }, "blocked", "needs your permission", vim.log.levels.WARN, true)
move({ state = "working" })
check(
	{ state = "blocked", kind = "question", msg = "which one?" },
	"blocked",
	"is waiting for your answer: which one?",
	vim.log.levels.WARN,
	true
)
move({ state = "working" })
check({ state = "blocked", kind = "auth" }, "blocked", "is waiting for credentials", vim.log.levels.WARN, true)
move({ state = "working" })
check({ state = "error", msg = "boom" }, "error", "[fake] A failed: boom", vim.log.levels.ERROR, true)

-- a blocked agent whose terminal is not on screen, then disappears on us
move({ state = "working" })
state.refresh()
probe = { running = true, state = "blocked", kind = "permission" }
state.refresh()
local before = #sent
probe = { running = false, state = "gone" }
state.refresh()
assert(#sent == before + 1, "an agent that vanishes while blocked notifies")
assert(sent[#sent].msg:find("exited while waiting for you", 1, true), "gone text: " .. sent[#sent].msg)
seen.gone = true

for _, name in ipairs({ "done", "blocked", "error", "gone" }) do
	assert(seen[name], "state reaches the user: " .. name)
end

----------------------------------------------------------------------
-- throttling
----------------------------------------------------------------------
state.configure({ gap = 60000 })
local throttled_before = #sent
probe = { running = true, state = "error", msg = "again" }
state.refresh()
probe = { running = true, state = "working" }
state.refresh()
probe = { running = true, state = "error", msg = "again" }
state.refresh()
throttled_before = #sent
assert(throttled_before > 0, "a new instance's first error notifies")
probe = { running = true, state = "working" }
state.refresh()
probe = { running = true, state = "error", msg = "again" }
state.refresh()
assert(#sent == throttled_before, "a repeated error inside the gap is throttled")

state.configure({ gap = 0 })
probe = { running = true, state = "working" }
state.refresh()
probe = { running = true, state = "error", msg = "again" }
state.refresh()
assert(#sent == throttled_before + 1, "gap = 0 disables throttling")

----------------------------------------------------------------------
-- user configuration
----------------------------------------------------------------------
state.configure({
	messages = {
		done = "✅ {name} 完成{msg}",
		error = false,
		question = { text = "❓ {backend}:{name} {kind}{msg}", level = "ERROR", sound = false },
		gone = "○ {name} 走了（{was}）",
		was = { blocked = "在等你", working = "在干活" },
	},
})

probe = { running = true, state = "working" }
state.refresh()
local done = move({ state = "done", msg = "all green" })
assert(done, "a reconfigured done still notifies")
assert(done.msg == "✅ A 完成: all green", "custom text: " .. done.msg)
assert(done.sound == true, "…keeping the default bell")

probe = { running = true, state = "working" }
state.refresh()
local quiet = move({ state = "error", msg = "nope" })
assert(quiet == nil, "error = false silences that state")

probe = { running = true, state = "working" }
state.refresh()
local asked = move({ state = "blocked", kind = "question", msg = "pick" })
assert(asked, "a per-kind override still notifies")
assert(asked.msg == "❓ fake:A question: pick", "per-kind text: " .. asked.msg)
assert(asked.level == vim.log.levels.ERROR, "per-kind level")
assert(asked.sound == false, "per-kind bell off")

probe = { running = true, state = "working" }
state.refresh()
probe = { running = true, state = "blocked", kind = "permission" }
state.refresh()
local left = move({ state = "gone", running = false })
assert(left, "gone still notifies when only its text is replaced")
assert(left.msg == "○ A 走了（在等你）", "translated was: " .. left.msg)

----------------------------------------------------------------------
-- the bell itself
----------------------------------------------------------------------
package.loaded["ask_agent.notify"] = nil
local notify = require("ask_agent.notify")
local bells = 0
local stdout = io.stdout
rawset(io, "stdout", {
	write = function()
		bells = bells + 1
	end,
	flush = function() end,
})

notify.notify("one", vim.log.levels.INFO, { sound = true })
assert(bells == 1, "sound = true rings even when the module default is off")

notify.setup({ sound = true })
notify.notify("two", vim.log.levels.INFO)
assert(bells == 1, "user-action notifications stay quiet even with notify_sound on")

notify.notify("three", vim.log.levels.INFO, { sound = false })
assert(bells == 1, "sound = false stays quiet")

-- Neovim's own default is belloff=all: honouring it would silence the plugin
-- for everyone who never touched the option, so the bell is written anyway and
-- `respect_belloff` is the opt-in to the old behaviour
vim.o.belloff = "all"
notify.notify("four", vim.log.levels.INFO, { sound = true })
assert(bells == 2, "belloff does not mute the plugin's own bell: " .. bells)
notify.respect_belloff = true
notify.notify("five", vim.log.levels.INFO, { sound = true })
assert(bells == 2, "respect_belloff asks for belloff to win")
notify.respect_belloff = false

-- a real sound instead of the terminal bell (most terminals are silent by default)
local ran
vim.system = function(cmd)
	ran = cmd
	return { wait = function() end }
end
notify.setup({ sound_cmd = "afplay /System/Library/Sounds/Glass.aiff" })
notify.notify("six", vim.log.levels.INFO, { sound = true })
assert(bells == 2, "a sound command replaces the bell: " .. bells)
assert(ran and ran[1] == "sh" and ran[3]:match("afplay"), "sound_cmd runs: " .. vim.inspect(ran))
notify.setup({ sound_cmd = { "afplay", "/x.aiff" } })
notify.notify("seven", vim.log.levels.INFO, { sound = true })
assert(vim.deep_equal(ran, { "afplay", "/x.aiff" }), "a list runs as-is: " .. vim.inspect(ran))
assert(bells == 2, "sound_cmd does not ring the terminal bell")
notify.sound_cmd = nil

-- several nvims watch the same agent: the first one to ring claims it for every
-- instance (a sound is then played once, not once per window)
notify.dedupe = true
local claim = vim.fn.stdpath("cache") .. "/ask-agent/sound/" .. vim.fn.sha256("agent:x"):sub(1, 32)
vim.fn.mkdir(vim.fn.fnamemodify(claim, ":h"), "p")
vim.fn.writefile({ tostring(vim.uv.os_getppid()) }, claim)
notify.notify("agent:x", vim.log.levels.INFO, { sound = true })
assert(bells == 2, "another live nvim already rang it: " .. bells)
vim.fn.writefile({ "999999" }, claim)
notify.notify("agent:x", vim.log.levels.INFO, { sound = true })
assert(bells == 3, "a dead owner's claim is taken over: " .. bells)
notify.dedupe = false
notify.notify("agent:x", vim.log.levels.INFO, { sound = true })
assert(bells == 4, "dedupe = false rings per instance: " .. bells)
notify.dedupe = true
vim.fn.delete(vim.fn.fnamemodify(claim, ":h"), "rf")

rawset(io, "stdout", stdout)

----------------------------------------------------------------------
-- notification history for :AskAgentNotify
----------------------------------------------------------------------
notify.notify("first line\nsecond line of a long error", vim.log.levels.ERROR)
local latest = notify.list()[1]
assert(latest.msg == "first line\nsecond line of a long error", "full text stays untruncated: " .. tostring(latest.msg))
assert(latest.level == vim.log.levels.ERROR, "level is recorded")
assert(#notify.list({ query = "second line" }) >= 1, "text filter matches the full message")
assert(#notify.list({ query = "error" }) >= 1, "level name filter works")
assert(notify.list({ query = "no-such-notification-xyz" })[1] == nil, "filter misses cleanly")
local ok, err = notify.show(latest)
assert(ok, "show opens the notification: " .. tostring(err))
local shown = table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n")
assert(shown:find("second line of a long error", 1, true), "viewer shows the full multi-line text: " .. shown)
vim.api.nvim_win_close(vim.api.nvim_get_current_win(), true)
notify.history_limit = 2
notify.notify("x1", vim.log.levels.INFO)
notify.notify("x2", vim.log.levels.INFO)
notify.notify("x3", vim.log.levels.INFO)
assert(#notify.list() == 2 and notify.list()[1].msg == "x3" and notify.list()[2].msg == "x2", "history keeps only the newest limit entries")
notify.history_limit = 200

print("NOTIFY OK")
