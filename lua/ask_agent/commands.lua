-- lua/ask_agent/commands.lua
---@brief The user commands. Keymaps stay out on purpose: commands are the API.

local M = {}
local notify = require("ask_agent.notify")

---@type table the ask_agent module itself (commands are its public interface)
local api

---@param deps table { api, icon_prefix, name_of, current, backends, aliases }
function M.install(deps)
	if M.installed then
		return
	end
	M.installed = true
	api = deps.api

	vim.api.nvim_create_user_command("AskAgent", function(args)
		api.ask({ default = args.args ~= "" and args.args or nil })
	end, {
		nargs = "*",
		desc = "Ask agent: open the ask window (or prefill it with [text]) and send with the current anchor",
	})
	vim.api.nvim_create_user_command("AskAgentBatch", function(args)
		api.batch_ask({ default = args.args ~= "" and args.args or nil })
	end, {
		nargs = "*",
		desc = "Ask agent: queue a question at the cursor instead of sending it now",
	})
	vim.api.nvim_create_user_command("AskAgentBatchSend", function(args)
		api.batch_send({ ids = args.args ~= "" and args.args or nil })
	end, {
		nargs = "?",
		desc = "Ask agent: send queued questions (all, or e.g. 3,5-7) to their agents",
	})
	vim.api.nvim_create_user_command("AskAgentBatchList", function()
		api.batch_list()
	end, { desc = "Ask agent: list queued questions (send/route/jump/edit/delete)" })
	vim.api.nvim_create_user_command("AskAgentDashboard", function()
		api.dashboard()
	end, { desc = "Ask agent: sidebar - agents with their queued and sent tasks" })
	vim.api.nvim_create_user_command("AskAgentDiff", function(args)
		local arg = args.args ~= "" and args.args or nil
		if arg == "head" then
			api.diff({ head = true })
		else
			api.diff({ id = arg })
		end
	end, {
		nargs = "?",
		complete = function()
			local ids = { "head" }
			for _, rec in ipairs(api.turns() or {}) do
				ids[#ids + 1] = rec.id:sub(1, 8)
			end
			return ids
		end,
		desc = "Ask agent: review what an agent changed (last turn, a turn id, or 'head' = since HEAD)",
	})
	vim.api.nvim_create_user_command("AskAgentCancel", function()
		local ok, sent = api.cancel(nil, function(done, err)
			if done then
				notify.notify("[ask_agent] Cancel requested", vim.log.levels.INFO)
			else
				notify.notify("[ask_agent] " .. tostring(err), vim.log.levels.WARN)
			end
		end)
		if not ok then
			notify.notify("[ask_agent] " .. tostring(sent), vim.log.levels.WARN)
		end
	end, { desc = "Ask agent: cancel the running turn (backend must support it, e.g. deck)" })

	vim.api.nvim_create_user_command("AskAgentTarget", function(args)
		if args.bang then
			api.pin(nil)
			notify.notify("[ask_agent] Cleared the manually pinned target", vim.log.levels.INFO)
			return
		end
		local items = api.targets()
		if args.args ~= "" then
			local ok, err = api.pin(args.args)
			if not ok then
				notify.notify("[ask_agent] " .. err, vim.log.levels.WARN)
			else
				notify.notify("[ask_agent] Target pinned to " .. args.args, vim.log.levels.INFO)
			end
			return
		end
		if #items == 0 then
			notify.notify("[ask_agent] Current backend has no available targets", vim.log.levels.WARN)
			return
		end
		for i, it in ipairs(items) do
			it.index = i
		end
		vim.ui.select(items, {
			prompt = "Pin sends to which target (:AskAgentTarget! to cancel)",
			format_item = function(item)
				return ("#%d %s%s  %s"):format(
					item.index or 0,
					deps.icon_prefix(deps.backends.get(item.backend or deps.current())),
					deps.name_of(item),
					item.cwd or "?"
				)
			end,
		}, function(item)
			if item then
				api.pin(tostring(item.id))
				if item.needs_session then
					local ok, deck = pcall(require, "ask_agent.backends.deck")
					if ok and deck.choose then
						deck.choose(vim.fn.getcwd(), function(chosen, err)
							if chosen then
								notify.notify("[ask_agent] StudyDeck → " .. chosen.label, vim.log.levels.INFO)
							elseif err then
								notify.notify("[ask_agent] " .. err, vim.log.levels.WARN)
							end
						end)
					end
				end
			end
		end)
	end, { nargs = "?", bang = true, desc = "Ask agent: pin or clear the target used for sending" })

	vim.api.nvim_create_user_command("AskAgentRename", function(args)
		local items = api.targets()
		if #items == 0 then
			notify.notify("[ask_agent] Current backend has no available targets", vim.log.levels.WARN)
			return
		end
		for i, it in ipairs(items) do
			it.index = i
		end
		vim.ui.select(items, {
			prompt = args.bang and "Clear the name of which instance"
				or "Rename which instance (:AskAgentRename! clears)",
			format_item = function(item)
				local bid = item.backend or deps.current()
				local alias = deps.aliases.get(item, bid)
				return ("#%d %s%s%s  %s"):format(
					item.index or 0,
					deps.icon_prefix(deps.backends.get(bid)),
					alias or item.label or item.id,
					alias and ("  (« " .. (item.label or item.id)) or "",
					vim.fn.fnamemodify(item.cwd or "?", ":~")
				)
			end,
		}, function(item)
			if not item then
				return
			end
			local bid = item.backend or deps.current()
			if args.bang then
				deps.aliases.clear(item, bid)
				require("ask_agent.state").invalidate_names()
				notify.notify(("[ask_agent] Cleared alias for #%d"):format(item.index or 0), vim.log.levels.INFO)
				return
			end
			vim.ui.input({
				prompt = ("#%d name (empty = clear): "):format(item.index or 0),
				default = deps.aliases.get(item, bid) or "",
			}, function(name)
				if name == nil then
					return
				end
				if not deps.aliases.set(item, bid, name) then
					notify.notify("[ask_agent] Could not write the alias to the cache file", vim.log.levels.WARN)
					return
				end
				require("ask_agent.state").invalidate_names()
				local now = deps.aliases.get(item, bid)
				notify.notify(
					now and ("[ask_agent] #%d is now called %s"):format(item.index or 0, now)
						or ("[ask_agent] Alias for #%d cleared"):format(item.index or 0),
					vim.log.levels.INFO
				)
			end)
		end)
	end, {
		nargs = 0,
		bang = true,
		desc = "Ask agent: give an instance an alias (shown in lists, same color in the map)",
	})

	-- Question history: a searchable ledger of delivered questions. Every action is
	-- local; nothing is re-sent behind your back.
	vim.api.nvim_create_user_command("AskAgentNotify", function(args)
		local query = args.args ~= "" and args.args or nil
		local items = notify.list({ query = query })
		if #items == 0 then
			notify.notify(
				query and ("[ask_agent] No notifications matching " .. query)
					or "[ask_agent] No notifications in this session yet",
				vim.log.levels.INFO
			)
			return
		end
		for i, item in ipairs(items) do
			item.index = i
		end
		vim.ui.select(items, {
			prompt = "ask-agent notifications (newest first)",
			format_item = function(item)
				local one = item.msg:gsub("%s*\n%s*", " "):gsub("\t", " ")
				local preview = require("ask_agent.text").fit(one, 76, { min = 2 }) or one
				return ("#%d %s %-5s %s"):format(
					item.index or 0,
					os.date("%H:%M:%S", item.ts or 0),
					notify.level_name(item.level),
					preview
				)
			end,
		}, function(item)
			if item then
				notify.show(item)
			end
		end)
	end, {
		nargs = "*",
		desc = "Ask agent: view recent notifications in full (optional text/level filter)",
	})
	vim.api.nvim_create_user_command("AskAgentHistory", function(args)
		local history = require("ask_agent.history")
		local recs = history.list({ query = args.args ~= "" and args.args or nil })
		if #recs == 0 then
			notify.notify(
				args.args ~= "" and "[ask_agent] no questions match " .. args.args
					or "[ask_agent] no questions recorded yet",
				vim.log.levels.INFO
			)
			return
		end
		local function stamp(rec)
			return os.date("%m-%d %H:%M", math.floor(rec.ts / 1000))
		end
		vim.ui.select(recs, {
			prompt = ("Questions (%d)"):format(#recs),
			format_item = function(rec)
				return stamp(rec) .. "  " .. history.describe(rec)
			end,
		}, function(rec)
			if not rec then
				return
			end
			vim.ui.select({ "put in the ask window", "copy text", "jump to code", "delete" }, {
				prompt = history.describe(rec),
			}, function(action)
				if action == "put in the ask window" then
					api.ask({ default = rec.text })
				elseif action == "copy text" then
					pcall(vim.fn.setreg, "+", rec.text)
					pcall(vim.fn.setreg, '"', rec.text)
					notify.notify("[ask_agent] Question copied", vim.log.levels.INFO)
				elseif action == "jump to code" then
					local ok, err = history.jump(rec)
					if not ok then
						notify.notify("[ask_agent] " .. (err or "cannot jump"), vim.log.levels.WARN)
					end
				elseif action == "delete" then
					history.remove(rec.id)
					notify.notify("[ask_agent] Question removed from history", vim.log.levels.INFO)
				end
			end)
		end)
	end, {
		nargs = "?",
		desc = "Ask agent: search questions sent before (re-ask / copy / jump / delete)",
	})

	-- Prompt library: templates rendered against the anchor captured at ask time.
	vim.api.nvim_create_user_command("AskAgentPrompt", function(args)
		local prompts = require("ask_agent.prompts")
		local name = args.args ~= "" and args.args or nil
		local visual = args.bang -- `:AskAgentPrompt!` captures the last visual selection
		if name then
			local ok, err = api.prompt(name, { visual = visual })
			if not ok then
				notify.notify("[ask_agent] " .. err, vim.log.levels.WARN)
			end
			return
		end
		local list = prompts.all()
		if #list == 0 then
			notify.notify(
				"[ask_agent] no prompts yet — :AskAgentPromptSave <name> stores the selection as one",
				vim.log.levels.INFO
			)
			return
		end
		vim.ui.select(list, {
			prompt = "Prompts",
			format_item = function(entry)
				return ("%s%s  [%s]"):format(entry.name, entry.desc and (" — " .. entry.desc) or "", entry.source)
			end,
		}, function(entry)
			if not entry then
				return
			end
			vim.ui.select({ "use", "copy text", "edit", "delete" }, { prompt = entry.name }, function(action)
				if action == "use" then
					local ok, err = api.prompt(entry.name, { visual = visual })
					if not ok then
						notify.notify("[ask_agent] " .. err, vim.log.levels.WARN)
					end
				elseif action == "copy text" then
					pcall(vim.fn.setreg, "+", entry.text)
					pcall(vim.fn.setreg, '"', entry.text)
					notify.notify("[ask_agent] Prompt copied", vim.log.levels.INFO)
				elseif action == "edit" then
					require("ask_agent.ui").input({
						title = ("Edit prompt %s ({{file}} {{line}} {{selection}} …)"):format(entry.name),
						default = entry.text,
						on_submit = function(text)
							local ok, err = prompts.save(entry.name, text, {
								desc = entry.desc,
								project = entry.source == "project",
							})
							notify.notify(
								ok and ("[ask_agent] Prompt saved: " .. entry.name)
									or ("[ask_agent] " .. (err or "could not save the prompt")),
								ok and vim.log.levels.INFO or vim.log.levels.WARN
							)
						end,
					})
				elseif action == "delete" then
					local ok, err = prompts.remove(entry.name)
					notify.notify(
						ok and ("[ask_agent] Prompt deleted: " .. entry.name)
							or ("[ask_agent] " .. (err or "could not delete the prompt")),
						ok and vim.log.levels.INFO or vim.log.levels.WARN
					)
				end
			end)
		end)
	end, {
		nargs = "?",
		bang = true,
		complete = function()
			local out = {}
			for _, entry in ipairs(require("ask_agent.prompts").all()) do
				out[#out + 1] = entry.name
			end
			return out
		end,
		desc = "Ask agent: use a prompt template, rendered against the anchor (! = include the selection)",
	})

	-- Store the selection (or the line under the cursor) as a prompt; `!` writes it
	-- into the repository instead of the global cache, so it travels with the code.
	vim.api.nvim_create_user_command("AskAgentPromptSave", function(args)
		local name = vim.trim(args.args or "")
		if name == "" then
			notify.notify("[ask_agent] usage: :AskAgentPromptSave <name>  (bang = project file)", vim.log.levels.WARN)
			return
		end
		local mode = vim.fn.mode()
		local body = ""
		if mode == "v" or mode == "V" or mode == "\22" then
			local sl = vim.fn.getpos("'<")[2]
			local el = vim.fn.getpos("'>")[2]
			if sl > 0 and el >= sl then
				body = table.concat(vim.api.nvim_buf_get_lines(0, sl - 1, el, false), "\n")
			end
		end
		if body == "" then
			body = vim.api.nvim_get_current_line()
		end
		require("ask_agent.ui").input({
			title = ("Save prompt %s%s ({{file}} {{line}} {{selection}} {{cwd}} …)"):format(
				name,
				args.bang and " → project" or " → global"
			),
			default = body,
			on_submit = function(text)
				local ok, err = api.prompt_save(name, text, { project = args.bang })
				notify.notify(
					ok and ("[ask_agent] Prompt saved: " .. name)
						or ("[ask_agent] " .. (err or "could not save the prompt")),
					ok and vim.log.levels.INFO or vim.log.levels.WARN
				)
			end,
		})
	end, {
		nargs = 1,
		bang = true,
		desc = "Ask agent: save the selection/current line as a prompt (bang = project file)",
	})

	vim.api.nvim_create_user_command("AskAgentHealth", function()
		-- Self-heal first (idempotent): retry missing companion installs, then report.
		pcall(require("ask_agent.integrations").install)
		vim.cmd("checkhealth ask_agent")
	end, { desc = "Ask agent: deploy missing companion components and open :checkhealth ask_agent" })
end

return M
