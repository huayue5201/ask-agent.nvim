-- tests/prompt.lua
-- Run from the repo root: nvim --headless --clean -l tests/prompt.lua
--
-- Covers the reverse channel: a request becomes a pending card, answering writes
-- one answer file (atomically, once), a retried request returns the current
-- status instead of a second card, bad payloads are refused instead of guessed,
-- and an expired request is never answered behind the agent's back.

vim.opt.rtp:prepend(vim.fn.getcwd())

local prompt = require("ask_agent.prompt")
local bridge = require("ask_agent.bridge")

local dir = vim.fn.tempname()
prompt.setup({ auto_open = false, dir = dir, ttl = 60000, grace = 0 })

local function answer_file(id)
	local f = io.open(dir .. "/" .. id .. ".json", "r")
	if not f then
		return nil
	end
	local body = f:read("*a")
	f:close()
	return vim.json.decode(body)
end

local function check(label, cond, extra)
	if not cond then
		print(("FAIL %s %s"):format(label, extra and vim.inspect(extra) or ""))
		vim.cmd("cq")
		return false
	end
	return true
end

-- 1. a request becomes pending, with and without a key
local r = prompt.request({
	id = "q1",
	method = "select",
	title = "Which file?",
	options = { "a.lua", "b.lua" },
	key = "fake:1",
})
check("queued", r.ok and r.status == "pending", r)
prompt.request({ id = "q2", method = "input", title = "Name?" })
check("pending all", prompt.count() == 2, prompt.count())
check("pending by key", prompt.count("fake:1") == 1, prompt.count("fake:1"))
local list = prompt.pending()
check("pending list", #list == 2, #list)

-- 2. options are validated: a value outside the list is refused, the request stays pending
local ok, err = prompt.answer("q1", { value = "c.lua" })
check("bad option refused", ok == false and err:match("not one of the options") ~= nil, err)
check("still pending after refusal", prompt.get("q1").status == "pending")

-- 3. answering by index writes exactly one file, and a second answer is refused
ok, err = prompt.answer("q1", { index = 2 })
check("answered", ok == true, err)
local f = answer_file("q1")
check("file content", f and f.answer.value == "b.lua", f)
check("file carries the key", f and f.key == "fake:1", f)
ok, err = prompt.answer("q1", { index = 1 })
check("second answer refused", ok == false and err:match("already answered") ~= nil, err)
check("answer file not overwritten", answer_file("q1").answer.value == "b.lua")
check("count dropped", prompt.count() == 1, prompt.count())

-- 4. idempotent replay of a request: same id, no duplicate card, current status back
local replay = prompt.request({ id = "q1", method = "select", title = "Which file?", options = { "a.lua", "b.lua" } })
check("replay answered", replay.ok and replay.status == "answered" and replay.answer.value == "b.lua", replay)
check("no duplicate", prompt.count() == 1, prompt.count())

-- 5. confirm accepts the words a user or a script would send
prompt.request({ id = "c1", method = "confirm", title = "Run it?", message = "rm -rf build/" })
ok = prompt.answer("c1", { value = "yes" })
check("confirm yes", ok and answer_file("c1").answer.confirmed == true, answer_file("c1"))
prompt.request({ id = "c2", method = "confirm", title = "Run it?" })
ok = prompt.answer("c2", { confirmed = false })
check("confirm no", ok and answer_file("c2").answer.confirmed == false, answer_file("c2"))
prompt.request({ id = "c3", method = "confirm", title = "Run it?" })
ok, err = prompt.answer("c3", { value = "maybe" })
check("confirm rejects garbage", ok == false, err)

-- 6. free text lands as {value}
prompt.request({ id = "i1", method = "input", title = "Branch?", placeholder = "main" })
check("input answered", prompt.answer("i1", { value = "feat/x" }), err)
check("input file", answer_file("i1").answer.value == "feat/x", answer_file("i1"))

-- 7. cancel is an answer, not a silent drop: the agent falls back to its own prompt
prompt.request({ id = "x1", method = "select", title = "Which?", options = { "a" } })
check("cancelled", prompt.cancel("x1"), err)
check("cancel file", answer_file("x1").answer.cancelled == true, answer_file("x1"))

-- 8. select without options, and an unknown method, are refused up front
local bad = prompt.request({ id = "bad1", method = "select", title = "nothing to pick" })
check("select needs options", bad.ok == false and bad.error:match("select needs options") ~= nil, bad)
local bad2 = prompt.request({ id = "bad2", method = "telepathy", title = "?" })
check("unknown method", bad2.ok == false and bad2.error:match("unknown method") ~= nil, bad2)

-- 9. an expired request is dropped without writing an answer (the agent already
--    resolved itself with its own default; a late file would only race it)
prompt.request({ id = "e1", method = "confirm", title = "late?", timeout = 30 })
vim.wait(600, function()
	return prompt.get("e1").status == "expired"
end)
check("expired", prompt.get("e1").status == "expired", prompt.get("e1").status)
check("expired writes nothing", answer_file("e1") == nil)
check("expired cannot be answered", prompt.answer("e1", { confirmed = true }) == false)

-- 10. closing nvim answers everything still open, so no agent is left hanging
prompt.request({ id = "l1", method = "input", title = "still there?" })
prompt.request({ id = "l2", method = "input", title = "and here?" })
local before = prompt.count()
local n = prompt.cancel_all()
check("cancel_all", n == before and before >= 2, { n = n, before = before })
check(
	"cancel_all wrote files",
	answer_file("l1").answer.cancelled == true and answer_file("l2").answer.cancelled == true
)
check("nothing pending at exit", prompt.count() == 0, prompt.count())

-- 11. the bridge is the agent-facing door: base64 JSON in, JSON out
local function call(req)
	return vim.json.decode(bridge.handle(vim.base64.encode(vim.json.encode(req))))
end
local rq = call({
	action = "prompt",
	id = "b1",
	method = "select",
	title = "Pick a target",
	options = { "one", "two" },
	key = "fake:9",
	timeout = 5000,
})
check("bridge prompt", rq.ok and rq.id == "b1" and rq.status == "pending", rq)
local pending = call({ action = "pending", key = "fake:9" })
check("bridge pending", pending.ok and pending.count == 1 and pending.prompt[1].title == "Pick a target", pending)
local ans = call({ action = "answer", id = "b1", value = "two" })
check("bridge answer", ans.ok, ans)
check("bridge answer file", answer_file("b1").answer.value == "two", answer_file("b1"))
check("bridge refuses a second answer", call({ action = "answer", id = "b1", value = "one" }).ok == false)
check("bridge answer needs an id", call({ action = "answer", value = "x" }).ok == false)

-- 12. a select answer carries the option's index, which is what a keys backend
--     has to press ("2", not "b.lua")
prompt.request({ id = "s1", method = "select", title = "Which?", options = { "a", "b", "c" } })
check("select by value", prompt.answer("s1", { value = "c" }), err)
f = answer_file("s1")
check("select index", f and f.answer.index == 3 and f.answer.value == "c", f)

-- 13. a card nvim started itself (the agent asked in its own terminal UI): the
--     answer has to be typed into that pane, and no answer file is written
local backends = require("ask_agent.backends")
local calls = {}
local fake = {
	id = "fakekeys",
	label = "fakekeys",
	targets = function()
		return { { id = "1", label = "pane1", cwd = vim.fn.getcwd(), pane = "%1" } }
	end,
	send = function()
		return true
	end,
	probe = function()
		return { running = true, state = "blocked", kind = "permission", msg = "Allow this command?" }
	end,
	respond = function(_, id, answer)
		calls[#calls + 1] = { id = id, answer = answer }
		return true
	end,
}
backends.register(fake)
local state = require("ask_agent.state")
state.refresh()
local rec = state.get("fakekeys:1")
check("fake agent blocked", rec and rec.state == "blocked", rec)

local e, cerr = prompt.compose("fakekeys:1")
check("compose", e and e.method == "confirm", cerr)
check("compose keeps the agent's question", e and e.message == "Allow this command?", e)
check("compose writes no file", e and answer_file(e.id) == nil)
check("local answer", prompt.answer(e.id, { confirmed = true }) and calls[1].answer.confirmed == true, calls[1])
check("local answer writes no file", answer_file(e.id) == nil)

-- a backend that cannot take the answer must not look delivered
fake.respond = function()
	return false, "that dialog takes no text"
end
local e2 = prompt.compose("fakekeys:1")
local ok3, err3 = prompt.answer(e2.id, { confirmed = false })
check("failed respond reported", ok3 == false and tostring(err3):match("no text") ~= nil, err3)
check("failed respond keeps the card", prompt.get(e2.id).status == "pending", prompt.get(e2.id))

-- agents without a respond hook cannot be answered from the card at all
fake.respond = nil
local e3, err4 = prompt.compose("fakekeys:1")
check("no respond hook refused", e3 == nil and err4:match("cannot take an answer") ~= nil, err4)

-- 14. "answer whatever needs me": the nearest blocked agent, without naming it
fake.respond = function(_, id, answer)
	calls[#calls + 1] = { id = id, answer = answer }
	return true
end
prompt.cancel_all()
ok, err = prompt.reply_nearest()
check("reply_nearest", ok == true, err)
check("reply_nearest opened a card", prompt.count("fakekeys:1") == 1, prompt.pending())
check("reply_nearest asks the way the agent's kind does", prompt.pending()[1].method == "confirm")
check("reply_nearest answers", prompt.reply_nearest("y") and calls[#calls].answer.confirmed == true, calls[#calls])

print("OK")
