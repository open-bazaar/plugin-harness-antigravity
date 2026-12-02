-- Read-only inspection of Antigravity's native local session state via bcn.fs.
-- Checks detached subagents, background task completions, unread high-priority
-- messages, and trailing SYSTEM_MESSAGE transcript wakes; strictly fail-open.
local bcn = require "bcn"
local fs = require "bcn.fs"
local values = require "values"

local state = {}

local PROFILE_ROOT = "~/.gemini/antigravity-cli"
local MAX_JSON_FILE_BYTES = 1024 * 1024
local MAX_DETACHED_CHILDREN = 64
local MAX_MESSAGE_FILES = 2048
local TRANSCRIPT_TAIL_CAPS = { 64 * 1024, 256 * 1024 }

local HIGH_PRIORITY_MESSAGE = "MESSAGE_PRIORITY_HIGH"
local LOW_PRIORITY_MESSAGE = "MESSAGE_PRIORITY_LOW"
local KILLED_SUBAGENT_STATE = "SUBAGENT_STATE_KILLED"

local function valid_session_id(session_id)
	if not values.is_string(session_id) or #session_id == 0 or #session_id > 64 then
		return nil
	end
	if session_id:match("^[A-Za-z0-9%-]+$") == nil then
		return nil
	end
	return session_id
end

local function read_json_file(path)
	local ok, raw = pcall(fs.read, path, { max_bytes = MAX_JSON_FILE_BYTES, no_follow = true })
	if not ok or not values.is_string(raw) or raw == "" then
		return nil
	end
	local dec_ok, parsed = pcall(bcn.json.decode, raw)
	if not dec_ok or not values.is_table(parsed) or values.is_array(parsed) then
		return nil
	end
	return parsed
end

local function inbox_entries(conversation_id)
	local dir = PROFILE_ROOT .. "/brain/" .. conversation_id .. "/.system_generated/messages"
	local ok, entries = pcall(fs.list, dir)
	if not ok or not values.is_table(entries) then
		return nil, nil
	end
	local names = {}
	for i = 1, #entries do
		local name = entries[i]
		if values.is_string(name) and values.ends_with(name, ".json") and name ~= "read.json" then
			names[#names + 1] = name
		end
	end
	if #names > MAX_MESSAGE_FILES then
		return nil, nil
	end
	return dir, names
end

local function read_inbox_messages(conversation_id)
	local dir, names = inbox_entries(conversation_id)
	if dir == nil then
		return {}
	end
	local messages = {}
	for i = 1, #names do
		local parsed = read_json_file(dir .. "/" .. names[i])
		if parsed ~= nil then
			messages[#messages + 1] = parsed
		end
	end
	return messages
end

local function detached_launch_call_id(message, root_session_id)
	if values.opt(message.sender) ~= root_session_id then
		return nil
	end
	local metadata = values.opt(message.sourceMetadata)
	if not values.is_table(metadata) then
		return nil
	end
	local tool = values.opt(metadata.tool)
	if not values.is_table(tool) then
		return nil
	end
	local conv_id = values.opt(tool.conversationId)
	if conv_id ~= nil and conv_id ~= root_session_id then
		return nil
	end
	local call = values.opt(tool.toolCall)
	if not values.is_table(call) or values.opt(call.name) ~= "invoke_subagent" then
		return nil
	end
	return values.nonempty_string(values.opt(call.id))
end

function state.active_subagent_calls(session_id, tool_call_set)
	if not values.is_table(tool_call_set) or next(tool_call_set) == nil then
		return {}
	end
	local valid_id = valid_session_id(session_id)
	if valid_id == nil then
		return {}
	end
	local subagents_dir = PROFILE_ROOT .. "/brain/" .. valid_id .. "/.system_generated/subagents"
	local ok, entries = pcall(fs.list, subagents_dir)
	if not ok or not values.is_table(entries) then
		return {}
	end
	local child_ids = {}
	for i = 1, #entries do
		local name = entries[i]
		if values.is_string(name) and values.ends_with(name, ".json") then
			local cid = valid_session_id(name:sub(1, #name - 5))
			if cid ~= nil then
				child_ids[#child_ids + 1] = cid
			end
		end
	end
	if #child_ids == 0 or #child_ids > MAX_DETACHED_CHILDREN then
		return {}
	end

	local reported = {}
	local parent_msgs = read_inbox_messages(valid_id)
	for i = 1, #parent_msgs do
		local sender = values.nonempty_string(values.opt(parent_msgs[i].sender))
		if sender ~= nil then
			reported[sender] = true
		end
	end

	local active = {}
	for i = 1, #child_ids do
		local child_id = child_ids[i]
		if not reported[child_id] then
			local descriptor = read_json_file(subagents_dir .. "/" .. child_id .. ".json")
			if descriptor ~= nil then
				local recorded_id = values.opt(descriptor.conversationId)
				if (recorded_id == nil or recorded_id == child_id)
					and values.opt(descriptor.state) ~= KILLED_SUBAGENT_STATE then
					local child_msgs = read_inbox_messages(child_id)
					for j = 1, #child_msgs do
						local launch_id = detached_launch_call_id(child_msgs[j], valid_id)
						if launch_id ~= nil and tool_call_set[launch_id] then
							active[#active + 1] = launch_id
							break
						end
					end
				end
			end
		end
	end
	return active
end

-- prune_completed_background_tasks drops any task IDs that have already delivered
-- a completion/cancel message to the session inbox, and returns whether any remain.
function state.has_live_background_tasks(session_id, task_id_set)
	if not values.is_table(task_id_set) or next(task_id_set) == nil then
		return false
	end
	local valid_id = valid_session_id(session_id)
	if valid_id == nil then
		return false
	end
	local parent_msgs = read_inbox_messages(valid_id)
	for i = 1, #parent_msgs do
		local sender = values.nonempty_string(values.opt(parent_msgs[i].sender))
		if sender ~= nil and task_id_set[sender] then
			task_id_set[sender] = nil
		end
	end
	return next(task_id_set) ~= nil
end

local function has_unread_high_priority_message(session_id)
	local dir, names = inbox_entries(session_id)
	if dir == nil or #names == 0 then
		return false
	end
	local receipts = {}
	local read_path = dir .. "/read.json"
	local stat_ok = pcall(fs.stat, read_path)
	if stat_ok then
		local raw_receipts = read_json_file(read_path)
		if raw_receipts == nil then
			return false
		end
		for k, v in pairs(raw_receipts) do
			if values.is_bool(v) then
				receipts[k] = v
			end
		end
	end
	for i = 1, #names do
		local name = names[i]
		local file_id = name:sub(1, #name - 5)
		if receipts[file_id] ~= true then
			local parsed = read_json_file(dir .. "/" .. name)
			if parsed ~= nil then
				local msg_id = values.opt(parsed.id)
				if not (values.is_string(msg_id) and receipts[msg_id] == true) then
					if values.opt(parsed.priority) == HIGH_PRIORITY_MESSAGE then
						return true
					end
				end
			end
		end
	end
	return false
end

local function read_last_transcript_step(session_id)
	local path = PROFILE_ROOT .. "/brain/" .. session_id .. "/.system_generated/logs/transcript.jsonl"
	local st_ok, st = pcall(fs.stat, path)
	if not st_ok or not values.is_table(st) or st.dir or (tonumber(st.size) or 0) <= 0 then
		return nil
	end
	local size = tonumber(st.size) or 0
	for i = 1, #TRANSCRIPT_TAIL_CAPS do
		local cap = TRANSCRIPT_TAIL_CAPS[i]
		local ok, chunk = pcall(fs.read, path, { max_bytes = cap, tail = true, no_follow = true })
		if not ok or not values.is_string(chunk) then
			return nil
		end
		local end_pos = #chunk
		while end_pos > 0 do
			local b = chunk:byte(end_pos)
			if b ~= 10 and b ~= 13 then
				break
			end
			end_pos = end_pos - 1
		end
		if end_pos == 0 then
			if size <= cap then
				return nil
			end
		else
			local trimmed = end_pos == #chunk and chunk or chunk:sub(1, end_pos)
			local nl = nil
			for pos = #trimmed, 1, -1 do
				if trimmed:byte(pos) == 10 then
					nl = pos
					break
				end
			end
			if nl ~= nil or size <= cap then
				local line = nl ~= nil and trimmed:sub(nl + 1) or trimmed
				local dec_ok, parsed = pcall(bcn.json.decode, line)
				if dec_ok and values.is_table(parsed) and not values.is_array(parsed) then
					return parsed
				end
				return nil
			end
		end
	end
	return nil
end

function state.has_pending_reply(session_id)
	local valid_id = valid_session_id(session_id)
	if valid_id == nil then
		return false
	end
	if has_unread_high_priority_message(valid_id) then
		return true
	end
	local last_step = read_last_transcript_step(valid_id)
	if last_step == nil or values.opt(last_step.type) ~= "SYSTEM_MESSAGE" then
		return false
	end
	local content = values.opt(last_step.content)
	if not values.is_string(content) then
		return true
	end
	return content:find("priority=" .. HIGH_PRIORITY_MESSAGE, 1, true) ~= nil
		or content:find("priority=" .. LOW_PRIORITY_MESSAGE, 1, true) == nil
end

function state.has_live_disk_work(session_id, subagent_call_set, background_task_set)
	local ok, busy = pcall(function()
		if #state.active_subagent_calls(session_id, subagent_call_set) > 0 then
			return true
		end
		if state.has_live_background_tasks(session_id, background_task_set) then
			return true
		end
		if state.has_pending_reply(session_id) then
			return true
		end
		return false
	end)
	return ok and busy == true
end

return state
