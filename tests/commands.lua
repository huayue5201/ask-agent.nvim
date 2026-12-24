-- Headless: nvim --headless --clean -l tests/commands.lua
-- The commands are the public interface, so they all have to exist after setup().
vim.opt.runtimepath:prepend(".")

local ask = require("ask_agent")
ask.setup({
	bridge = false,
	persist = false,
	state_interval = 60000,
	default = "fake",
	extra = {
		{
			id = "fake",
			label = "fake",
			targets = function()
				return {}
			end,
			send = function()
				return true
			end,
		},
	},
})

local want = {
	"AskAgent",
	"AskAgentBatch",
	"AskAgentBatchSend",
	"AskAgentBatchList",
	"AskAgentDashboard",
	"AskAgentDiff",
	"AskAgentCancel",
	"AskAgentTarget",
	"AskAgentRename",
	"AskAgentHistory",
	"AskAgentPrompt",
	"AskAgentPromptSave",
	"AskAgentHealth",
}
for _, name in ipairs(want) do
	assert(vim.fn.exists(":" .. name) == 2, "missing command :" .. name)
end

-- The trimmed surface: these had commands once and are API/UI-only now.
local gone = {
	"AskAgentVisual",
	"AskAgentBatchVisual",
	"AskAgentBatchRoute",
	"AskAgentBatchDelete",
	"AskAgentBatchUndo",
	"AskAgentBatchClear",
	"AskAgentPi",
	"AskAgentPicker",
	"AskAgentDeckTarget",
	"AskAgentSnapshot",
}
for _, name in ipairs(gone) do
	assert(vim.fn.exists(":" .. name) == 0, "command :" .. name .. " should be gone")
end

assert(vim.fn.exists(":AskAgentNotify") == 2, "AskAgentNotify command is installed")

-- :AskAgent [text] takes text, so the docs are true.
local cmds = vim.api.nvim_get_commands({})
assert(cmds.AskAgent.nargs == "*", "AskAgent must accept [text]")

-- The picker default is a setup option now; the live API still switches it.
assert(ask.picker() == "map", "default picker")
assert(ask.picker("list") == "list", "picker API switches to list")
assert(ask.picker() == "list", "picker switched")
assert(ask.picker("nonsense") == "list", "invalid picker is refused")
assert(ask.picker() == "list", "invalid picker keeps the old one")

print("COMMANDS OK")
