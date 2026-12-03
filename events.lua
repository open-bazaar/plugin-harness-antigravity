-- Project native Antigravity ACP session updates into 0.4 Harness events.
local bcn = require "bcn"
local values = require "values"

local events = {}

local EMPTY = values.EMPTY

local USAGE_FIELDS = {
	{ src = "inputTokens", dst = "input_tokens" },
	{ src = "cachedReadTokens", dst = "cached_input_tokens" },
	{ src = "cachedWriteTokens", dst = "cache_write_input_tokens" },
	{ src = "outputTokens", dst = "output_tokens" },
	{ src = "thoughtTokens", dst = "reasoning_output_tokens" },
	{ src = "totalTokens", dst = "total_tokens" },
}

local EXECUTOR_ERROR_PREFIX <const> = "\n⚠ "
local SCHEDULE_TITLES = {
	["Run schedule"] = true,
	["Running schedule"] = true,
}
local SUBAGENT_TITLES = {
	["Run invoke_subagent"] = true,
	["Running invoke_subagent"] = true,
}

local Usage = {}
Usage.__index = Usage

function events.new_usage()
	return setmetatable({
		tokens = {},
		context_window = nil,
	}, Usage)
end

function Usage:account(usage)
	local counts = {}
	if type(usage) == "table" then
		for i = 1, #USAGE_FIELDS do
			local f = USAGE_FIELDS[i]
			local val = usage[f.src]
			if values.is_int(val) then
				counts[f.dst] = val
				self.tokens[f.dst] = (self.tokens[f.dst] or 0) + val
			end
		end
	end
	return self:event(counts)
end

function Usage:event(last)
	return {
		type = "usage.updated",
		total = values.copy_shallow(self.tokens),
		last = last,
		model_context_window = self.context_window,
	}
end

function events.current_option(packet, identifier)
	if type(packet) ~= "table" then
		return nil
	end
	local opts = packet.configOptions
	if type(opts) ~= "table" then
		return nil
	end
	for i = 1, #opts do
		local entry = opts[i]
		if type(entry) == "table" and entry.id == identifier then
			return values.nonempty_string(entry.currentValue)
		end
	end
	return nil
end

local function tool_outlives_prompt(record)
	local raw_input = record.rawInput
	if type(raw_input) == "table" and raw_input.IsDaemon == true then
		return false
	end
	if record.name == "schedule" or SCHEDULE_TITLES[record.title] then
		return true
	end
	return record.kind == "execute"
end

local function is_subagent_launch(record)
	return record.name == "invoke_subagent" or SUBAGENT_TITLES[record.title] == true
end

local function executor_error_text(text)
	if values.starts_with(text, EXECUTOR_ERROR_PREFIX) and text:byte(#text) == 10 then
		local message = bcn.text.trim(text:sub(#EXECUTOR_ERROR_PREFIX + 1, #text - 1))
		if message ~= "" then
			return message
		end
	end
	return nil
end

local TurnEvents = {}
TurnEvents.__index = TurnEvents

function events.new_turn_events(usage)
	return setmetatable({
		usage = usage,
		tools = {}, -- toolCallId -> merged record
		outliving_tools = {}, -- toolCallId -> true
		outliving_count = 0,
		subagent_calls = {}, -- toolCallId -> true
		trailing_error = nil,
		reply_open = false,
	}, TurnEvents)
end

function TurnEvents:has_outliving_tools()
	return self.outliving_count > 0
end

function TurnEvents:tool(update)
	local call_id = update.toolCallId
	if type(call_id) ~= "string" or call_id == "" then
		return nil
	end
	local record = self.tools[call_id]
	local first = (record == nil)
	if record == nil then
		record = {}
		self.tools[call_id] = record
	end
	for k, v in pairs(update) do
		record[k] = v
	end
	local now_outliving = record.status == "in_progress" and tool_outlives_prompt(record)
	if now_outliving ~= (self.outliving_tools[call_id] == true) then
		if now_outliving then
			self.outliving_tools[call_id] = true
			self.outliving_count = self.outliving_count + 1
		else
			self.outliving_tools[call_id] = nil
			self.outliving_count = self.outliving_count - 1
		end
	end
	if is_subagent_launch(record) then
		self.subagent_calls[call_id] = true
	end
	local status = update.status
	local is_completed = (status == "completed")
	local is_failed = (status == "failed")
	if not first and not is_completed and not is_failed then
		return nil
	end
	local name = values.nonempty_string(record.name)
		or values.nonempty_string(record.title)
		or values.nonempty_string(record.kind)
		or "tool"
	local arguments = values.opt(record.rawInput)
	local output = values.opt(record.rawOutput)
	local detail
	if name == "call_mcp_tool" and type(arguments) == "table" and not bcn.json.is_array(arguments) then
		detail = {
			kind = "mcp",
			server = values.opt(arguments.ServerName),
			tool = values.opt(arguments.ToolName),
			arguments = bcn.json.strip_nulls(arguments.Arguments),
			result = type(output) == "string" and output or nil,
		}
	elseif record.kind == "execute"
		and type(arguments) == "table"
		and type(arguments.CommandLine) == "string" then
		local result = type(output) == "table" and output or EMPTY
		detail = {
			kind = "command",
			command = arguments.CommandLine,
			cwd = values.opt(arguments.Cwd),
			description = values.opt(arguments.toolSummary),
			exit_code = values.opt(result.exit_code),
			output = values.opt(result.output),
		}
	else
		detail = {
			kind = "other",
			name = name,
			input = bcn.json.strip_nulls(arguments),
			output = bcn.json.strip_nulls(output),
		}
	end
	local call = {
		call_id = call_id,
		name = name,
		detail = detail,
	}
	local started = first and { type = "tool.started", call = call } or nil
	local terminal = nil
	if is_completed then
		terminal = { type = "tool.completed", call = call }
	elseif is_failed then
		local err_msg = type(output) == "table" and output.error or nil
		terminal = {
			type = "tool.failed",
			call = call,
			error_message = type(err_msg) == "string" and err_msg or nil,
		}
	end
	if started ~= nil then
		return started, terminal
	end
	return terminal
end

local NON_RECOVERY_UPDATES = {
	config_option_update = true,
	usage_update = true,
	available_commands_update = true,
	current_mode_update = true,
	session_info_update = true,
}

-- update projects a native ACP sessionUpdate into 0, 1, or 2 Harness event payloads
-- via multi-return so hot token deltas avoid allocating a single-element wrapper array.
function TurnEvents:update(data)
	local event = data.sessionUpdate
	if event == "agent_message_chunk" or event == "agent_thought_chunk" then
		local content = data.content
		if type(content) == "table" and content.type == "text" and type(content.text) == "string" then
			local text = content.text
			if event == "agent_message_chunk" then
				self.trailing_error = executor_error_text(text)
			else
				self.trailing_error = nil
			end
			if text ~= "" then
				self.reply_open = true
			end
			return {
				type = "content.delta",
				kind = event == "agent_message_chunk" and "agent_message" or "reasoning_text",
				text = text,
			}
		end
		self.trailing_error = nil
		return nil
	end
	if not NON_RECOVERY_UPDATES[event] then
		self.trailing_error = nil
	end
	if event == "plan" then
		local entries = data.entries
		local text = ""
		if type(entries) == "table" and #entries > 0 then
			local parts = table.create(#entries)
			for i = 1, #entries do
				local entry = entries[i]
				if type(entry) == "table" and type(entry.content) == "string" then
					parts[#parts + 1] = entry.content
				end
			end
			text = table.concat(parts, "\n")
		end
		return {
			type = "content.delta",
			kind = "plan",
			text = text,
		}
	elseif event == "tool_call" or event == "tool_call_update" then
		return self:tool(data)
	elseif event == "usage_update" then
		self.reply_open = false
		self.usage.context_window = values.opt(data.size)
		return self.usage:event(nil)
	elseif event == "config_option_update" then
		local model = events.current_option(data, "model")
		if model ~= nil then
			return { type = "model.updated", model = model }
		end
	end
	return nil
end

return events
