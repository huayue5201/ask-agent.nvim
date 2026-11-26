-- Headless: nvim --headless --clean -l tests/rex.lua
-- The event stream is parsed here; nothing is spawned, so this runs without rex.
vim.opt.runtimepath:prepend(".")

local rex = require("ask_agent.status.rex")

local line =
	'{"type":"session_event","payload":{"session_id":"s","event":{"type":"terminal.program_status_changed","payload":{"id":"","record":{"state":"blocked","kind":"permission","msg":"run tests?"},"reason":"report"}}}}'
local ev = rex.parse_line(line)
assert(ev and ev.type == "terminal.program_status_changed", "event type")
assert(ev.payload.record.state == "blocked" and ev.payload.record.kind == "permission", "record survives parsing")

assert(rex.parse_line("not json") == nil, "garbage line")
assert(rex.parse_line('{"type":"reply"}') == nil, "non-session event")
assert(rex.parse_line('{"type":"session_event","payload":{}}') == nil, "session event without an event")

rex.invalidate() -- must not throw with an empty cache

-- Layout adapter: which session the map should draw. `$REX_SESSION` is authoritative;
-- an embedded editor that only inherits `$REX_BLOCK` asks the block instead (spawns
-- nothing without a CLI, so the no-CLI case is testable here).
local layout = require("ask_agent.layouts").get("rex")
local saved_session, saved_block = vim.env.REX_SESSION, vim.env.REX_BLOCK
vim.env.REX_SESSION, vim.env.REX_BLOCK = "session:1", "block:1"
assert(layout.session() == "session:1", "REX_SESSION wins")
vim.env.REX_SESSION = nil
local cli = require("ask_agent.rex_cli")
local path = cli.path
cli.path = function()
	return nil
end
assert(layout.session() == nil, "no session and no rex CLI -> cannot resolve")
assert(layout.available() == false, "the map is unusable without a session")
cli.path = path
vim.env.REX_BLOCK = nil
assert(layout.session() == nil, "no rex at all -> nil")
-- `session_of`: a target that only knows its block (a pi registry entry written
-- inside an embedded editor has no `$REX_SESSION`) asks rex which session holds it,
-- once per block.
local real_system = vim.system
local asked = {}
vim.system = function(cmd)
	table.insert(asked, table.concat(cmd, " "))
	return {
		wait = function()
			return { code = 0, stdout = '{"session_id":"session:9"}' }
		end,
	}
end
cli.path = function()
	return "rex"
end
assert(layout.session_of("block:9") == "session:9", "a block resolves to its session")
assert(layout.session_of("block:9") == "session:9", "and the answer is cached")
assert(#asked == 1, "one inspect per block, got: " .. vim.inspect(asked))
assert(layout.session_of(nil) == nil, "no block, no session")
vim.system = real_system

-- `by_pid`: a target that never registered its block (a pi older than the `rex` field)
-- is still placed, because rex reports each block's foreground process and ancestors.
vim.env.REX_SESSION = "session:x"
vim.system = function(cmd)
	local line = table.concat(cmd, " ")
	local out
	if line:match("session inspect") then
		out = {
			windows = {
				{
					window_id = "w1",
					layers = { { kind = "tiled", layout = { block_id = "block:a", rect = { 0, 0, 1, 1 } } } },
				},
				{
					window_id = "w2",
					layers = { { kind = "tiled", layout = { block_id = "block:b", rect = { 0, 0, 1, 1 } } } },
				},
			},
		}
	elseif line:match("%-b block:a ") then
		out = { foreground = { pid = 10 }, ancestors = { { pid = 5 } } }
	elseif line:match("%-b block:b ") then
		out = { child = { pid = 20 } }
	end
	return {
		wait = function()
			return { code = out and 0 or 1, stdout = out and vim.json.encode(out) or "" }
		end,
	}
end
cli.path = function()
	return "rex"
end
assert(layout.by_pid(20) == "block:b", "a foreground pid finds its pane")
assert(layout.by_pid(10) == "block:a", "so does the block's own foreground")
assert(layout.by_pid(5) == "block:a", "and an ancestor (the shell holding a TUI)")
assert(layout.by_pid(99) == nil, "an unknown pid stays unplaced")
assert(layout.by_pid(nil) == nil, "no pid, no pane")
vim.system = real_system
cli.path = path
vim.env.REX_SESSION, vim.env.REX_BLOCK = saved_session, saved_block

print("REX OK")
