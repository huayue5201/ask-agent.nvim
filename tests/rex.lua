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
vim.env.REX_SESSION, vim.env.REX_BLOCK = saved_session, saved_block

print("REX OK")
