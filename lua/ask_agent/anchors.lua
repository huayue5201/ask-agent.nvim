---@brief Refresh task anchors from the plugin that filed them.
--
-- A plugin that dispatches work through `ask.send(..., { correlation = ..., anchor = ... })`
-- owns the task's real location: its own anchor tracker may move the task's line/col
-- while the agent is editing the file. ask-agent records the anchor as a snapshot at
-- dispatch time, so a jump later needs a way to ask the source plugin for the current
-- one. Resolvers are registered by those plugins and receive the task's correlation.
-- The first non-nil anchor wins; a throwing resolver is ignored like any other
-- optional integration.

local M = {}

local resolvers = {}

---Register a resolver: `fn(correlation, anchor) -> anchor|nil`.
---@param fn fun(correlation: table, anchor: table|nil): table|nil
---@return fun()|nil unregister
function M.register(fn)
	if type(fn) ~= "function" then
		return nil
	end
	resolvers[#resolvers + 1] = fn
	return function()
		for i = #resolvers, 1, -1 do
			if resolvers[i] == fn then
				table.remove(resolvers, i)
				return
			end
		end
	end
end

---Ask registered resolvers for the current anchor of a correlated task.
---@param correlation table|nil
---@param anchor table|nil stale anchor, for resolvers that want to compare
---@return table|nil anchor
function M.resolve(correlation, anchor)
	if type(correlation) ~= "table" then
		return nil
	end
	for _, fn in ipairs(resolvers) do
		local ok, fresh = pcall(fn, correlation, anchor)
		if ok and type(fresh) == "table" then
			return fresh
		end
	end
	return nil
end

return M
