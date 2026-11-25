-- tests/changes.lua
-- Run from the repo root: nvim --headless --clean -l tests/changes.lua
--
-- Covers the live view: a baseline tree becomes the left side of a diff that is
-- re-swept on demand, the counts add up over all files, hunks become signs in the
-- buffer that shows the worktree, a modified buffer gets no signs (its line numbers
-- have moved), and stopping an agent takes the marks away again.

vim.opt.rtp:prepend(vim.fn.getcwd())

local git = require("ask_agent.git")
local snapshot = require("ask_agent.snapshot")
local changes = require("ask_agent.changes")

local function sh(cwd, cmd)
	local res = vim.system({ "sh", "-c", cmd }, { cwd = cwd, text = true }):wait()
	assert(res.code == 0, ("cmd failed: %s\n%s"):format(cmd, res.stderr))
	return (res.stdout or ""):gsub("%s+$", "")
end

local function check(label, cond, extra)
	if not cond then
		print(("FAIL %s %s"):format(label, extra and vim.inspect(extra) or ""))
		vim.cmd("cq")
		return false
	end
	return true
end

---Wait for the next sweep of `session` to land.
local function settle(session, timeout)
	local before = session.data and session.data.ts or 0
	local ok = vim.wait(timeout or 8000, function()
		return not session.busy and session.data ~= nil and session.data.ts >= before
	end, 20)
	assert(ok, "the sweep never landed")
	return session.data
end

local dir = vim.fn.tempname()
vim.fn.mkdir(dir, "p")
sh(dir, "git init -q -b main && git config user.email t@t && git config user.name t")
sh(dir, "printf 'one\\ntwo\\nthree\\n' > a.txt && printf 'x\\n' > b.txt")
sh(dir, "git add -A && git commit -qm init")

changes.setup({ interval = 500, signs = true })
snapshot.setup({ path = vim.fn.tempname() .. ".json" })

-- 1. the baseline is the turn-start tree when snapshot already opened one
local turn = assert(snapshot.begin({ cwd = dir, backend = "test", agent = "a1", trigger = "manual" }))
local session = assert(changes.watch("test", "a1", dir))
assert(session.start == turn.start, "the live diff starts at the turn boundary")
assert(session.root == sh(dir, "git rev-parse --show-toplevel"), "the session knows the root")
assert(changes.text(session.key) == "", "nothing changed yet")

-- 2. the agent writes: one modified file, one new file
sh(dir, "printf 'one\\nTWO-CHANGED\\nthree\\nfour\\nfive\\n' > a.txt")
sh(dir, "printf 'brand new\\n' > c.txt")

changes.refresh(session.key)
local data = settle(session)
check("file count", data.count == 2, data.count)
check("added lines", data.added == 4, data.added)
check("removed lines", data.removed == 1, data.removed)
check("summary text", changes.text(session.key) == "2f +4 −1", changes.text(session.key))
check(
	"untracked file is listed",
	vim.tbl_contains(
		vim.tbl_map(function(f)
			return f.path
		end, data.files),
		"c.txt"
	),
	data.files
)

-- 3. hunks become signs in the buffer that shows the file
local file_a
for _, f in ipairs(data.files) do
	if f.path == "a.txt" then
		file_a = f
	end
end
check("a.txt has hunks", file_a and #file_a.hunks > 0, file_a)
vim.cmd.edit(vim.fn.fnameescape(file_a.abs))
local ns = vim.api.nvim_get_namespaces()["ask_agent_changes"]
local marks = vim.api.nvim_buf_get_extmarks(0, ns, 0, -1, { details = true })
check("signs painted in the open buffer", #marks == #file_a.hunks, { #marks, #file_a.hunks })
local details = marks[1] and marks[1][4]
check("sign is a hunk marker", details and vim.tbl_contains({ "+", "−" }, vim.trim(details.sign_text)), details)

-- 4. a modified buffer gets no signs: its line numbers no longer match the worktree
vim.api.nvim_buf_set_lines(0, 0, 0, false, { "unsaved edit" })
changes.refresh(session.key)
settle(session)
marks = vim.api.nvim_buf_get_extmarks(0, ns, 0, -1, {})
check("no signs over a modified buffer", #marks == 0, #marks)

-- 5. answering "saved" brings them back
vim.cmd("silent write")
changes.refresh(session.key)
settle(session)
marks = vim.api.nvim_buf_get_extmarks(0, ns, 0, -1, {})
check("signs return once the buffer matches the worktree", #marks > 0, #marks)

-- 6. turning signs off clears what is on screen and keeps the numbers
changes.signs = false
changes.refresh(session.key)
settle(session)
marks = vim.api.nvim_buf_get_extmarks(0, ns, 0, -1, {})
check("signs off clears the marks", #marks == 0, #marks)
check("numbers survive signs off", changes.text(session.key) ~= "", changes.text(session.key))
changes.signs = true

-- 7. a sweep that finishes after the agent stopped is dropped, not applied
changes.unwatch(session.key)
check("session is gone", changes.get(session.key) == nil)
check("marks are gone", #vim.api.nvim_buf_get_extmarks(0, ns, 0, -1, {}) == 0)
check("statusline is empty without a live agent", changes.statusline() == "", changes.statusline())

-- 8. watching again re-reads the worktree (a fresh baseline, so a quiet worktree)
local again = assert(changes.watch("test", "a3", dir))
changes.refresh(again.key)
local quiet = settle(again)
check("a fresh baseline sees a quiet worktree", quiet.count == 0, quiet.count)

-- 9. without a repository nothing is followed
local plain = vim.fn.tempname()
vim.fn.mkdir(plain, "p")
local none, why = changes.watch("test", "a2", plain)
check("no repository, no session", none == nil and why ~= nil, why)

-- 10. the async snapshot agrees with the synchronous one
local sync_tree = assert(git.snapshot(dir))
local async_tree
git.snapshot_async(dir, function(tree)
	async_tree = tree
end)
assert(
	vim.wait(8000, function()
		return async_tree ~= nil
	end, 20),
	"snapshot_async never called back"
)
check("async snapshot == sync snapshot", async_tree == sync_tree, { async_tree, sync_tree })

changes.clear()
print("OK")
