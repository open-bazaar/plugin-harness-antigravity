-- Read-only inspection of Antigravity's native local session state via bcn.fs.
-- Checks detached subagents, background task completions, unread high-priority
-- messages, and trailing SYSTEM_MESSAGE transcript wakes; strictly fail-open.
local bcn = require "bcn"
local fs = require "bcn.fs"
local values = require "values"

local state = {}

local EMPTY = values.EMPTY

local PROFILE_ROOT <const> = "~/.gemini/antigravity-cli"
local MAX_SESSION_ID_LEN <const> = 64
local MAX_JSON_FILE_BYTES <const> = 1024 * 1024
local MAX_DETACHED_CHILDREN <const> = 64
local MAX_MESSAGE_FILES <const> = 2048

local HIGH_PRIORITY_MESSAGE <const> = "MESSAGE_PRIORITY_HIGH"
local KILLED_SUBAGENT_STATE <const> = "SUBAGENT_STATE_KILLED"
local HIGH_PRIORITY_TAG <const> = "priority=MESSAGE_PRIORITY_HIGH"
local LOW_PRIORITY_TAG <const> = "priority=MESSAGE_PRIORITY_LOW"

local READ_JSON_OPTS = { max_bytes = MAX_JSON_FILE_BYTES, no_follow = true }
local TRANSCRIPT_TAIL_OPTS = {
	{ max_bytes = 64 * 1024, tail = true, no_follow = true },
	{ max_bytes = 256 * 1024, tail = true, no_follow = true },
}

local function valid_session_id(session_id)
	if type(session_id) ~= "string" or #session_id == 0 or #session_id > MAX_SESSION_ID_LEN then
		return nil
	end
	if session_id:match("^[A-Za-z0-9%-]+$") == nil then
		return nil
	end
	return session_id
end

local function read_json_file(path)
	local ok, raw = pcall(fs.read, path, READ_JSON_OPTS)
	if not ok or type(raw) ~= "string" or raw == "" then
		return nil
	end
	local dec_ok, parsed = pcall(bcn.json.decode, raw)
	if not dec_ok or type(parsed) ~= "table" or bcn.json.is_array(parsed) then
		return nil
	end
	return parsed
end

local function inbox_entries(conversation_id)
	local dir = PROFILE_ROOT .. "/brain/" .. conversation_id .. "/.system_generated/messages"
	local ok, entries = pcall(fs.list, dir)
	if not ok or type(entries) ~= "table" then
		return nil, nil
	end
	local names = table.create(math.min(#entries, MAX_MESSAGE_FILES + 1), 0)
	for i = 1, #entries do
		local name = entries[i]
		if values.ends_with(name, ".json") and name ~= "read.json" then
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
	if dir == nil or #names == 0 then
		return EMPTY
	end
	local messages = table.create(#names)
	for i = 1, #names do
		local parsed = read_json_file(dir .. "/" .. names[i])
		if parsed ~= nil then
			messages[#messages + 1] = parsed
		end
	end
	return messages
end

local function detached_launch_call_id(message, root_session_id)
	if message.sender ~= root_session_id then
		return nil
	end
	local metadata = message.sourceMetadata
	if type(metadata) ~= "table" then
		return nil
	end
	local tool = metadata.tool
	if type(tool) ~= "table" then
		return nil
	end
	local conv_id = values.opt(tool.conversationId)
	if conv_id ~= nil and conv_id ~= root_session_id then
		return nil
	end
	local call = tool.toolCall
	if type(call) ~= "table" or call.name ~= "invoke_subagent" then
		return nil
	end
	return values.nonempty_string(call.id)
end

function state.has_active_subagent(session_id, tool_call_set)
	if type(tool_call_set) ~= "table" or next(tool_call_set) == nil then
		return false
	end
	local valid_id = valid_session_id(session_id)
	if valid_id == nil then
		return false
	end
	local subagents_dir = PROFILE_ROOT .. "/brain/" .. valid_id .. "/.system_generated/subagents"
	local ok, entries = pcall(fs.list, subagents_dir)
	if not ok or type(entries) ~= "table" then
		return false
	end
	local child_ids = table.create(math.min(#entries, MAX_DETACHED_CHILDREN + 1), 0)
	for i = 1, #entries do
		local name = entries[i]
		if values.ends_with(name, ".json") then
			local cid = valid_session_id(name:sub(1, #name - 5))
			if cid ~= nil then
				child_ids[#child_ids + 1] = cid
			end
		end
	end
	if #child_ids == 0 or #child_ids > MAX_DETACHED_CHILDREN then
		return false
	end

	local reported = {}
	local parent_msgs = read_inbox_messages(valid_id)
	for i = 1, #parent_msgs do
		local sender = values.nonempty_string(parent_msgs[i].sender)
		if sender ~= nil then
			reported[sender] = true
		end
	end

	for i = 1, #child_ids do
		local child_id = child_ids[i]
		if not reported[child_id] then
			local descriptor = read_json_file(subagents_dir .. "/" .. child_id .. ".json")
			if descriptor ~= nil then
				local recorded_id = values.opt(descriptor.conversationId)
				if (recorded_id == nil or recorded_id == child_id)
					and descriptor.state ~= KILLED_SUBAGENT_STATE then
					local child_msgs = read_inbox_messages(child_id)
					for j = 1, #child_msgs do
						local launch_id = detached_launch_call_id(child_msgs[j], valid_id)
						if launch_id ~= nil and tool_call_set[launch_id] then
							return true
						end
					end
				end
			end
		end
	end
	return false
end

-- has_live_background_tasks drops any task IDs that have already delivered
-- a completion/cancel message to the session inbox, and returns whether any remain.
function state.has_live_background_tasks(session_id, task_id_set)
	if type(task_id_set) ~= "table" or next(task_id_set) == nil then
		return false
	end
	local valid_id = valid_session_id(session_id)
	if valid_id == nil then
		return false
	end
	local parent_msgs = read_inbox_messages(valid_id)
	for i = 1, #parent_msgs do
		local sender = values.nonempty_string(parent_msgs[i].sender)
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
	local receipts = EMPTY
	local read_path = dir .. "/read.json"
	local read_ok, raw = pcall(fs.read, read_path, READ_JSON_OPTS)
	if read_ok then
		if type(raw) ~= "string" or raw == "" then
			return false
		end
		local dec_ok, raw_receipts = pcall(bcn.json.decode, raw)
		if not dec_ok or type(raw_receipts) ~= "table" or bcn.json.is_array(raw_receipts) then
			return false
		end
		receipts = raw_receipts
	elseif type(raw) ~= "table" or raw.code ~= "not_found" then
		return false
	end
	for i = 1, #names do
		local name = names[i]
		local file_id = name:sub(1, #name - 5)
		if receipts[file_id] ~= true then
			local parsed = read_json_file(dir .. "/" .. name)
			if parsed ~= nil then
				local msg_id = parsed.id
				if not (type(msg_id) == "string" and receipts[msg_id] == true) then
					if parsed.priority == HIGH_PRIORITY_MESSAGE then
						return true
					end
				end
			end
		end
	end
	return false
end

local TAIL_WINDOW <const> = 4096

local function extract_last_line(chunk, size, cap)
	local n = #chunk
	if n == 0 then
		return nil, size <= cap
	end
	local win = n > TAIL_WINDOW and (n - TAIL_WINDOW + 1) or 1
	local _, end_pos = chunk:find("^.*[^\r\n]", win)
	if end_pos == nil then
		if win == 1 then
			return nil, size <= cap
		end
		_, end_pos = chunk:find("^.*[^\r\n]")
		if end_pos == nil then
			return nil, size <= cap
		end
	end
	local nl
	if end_pos >= win then
		local tail = (win == 1 and end_pos == n) and chunk or chunk:sub(win, end_pos)
		local _, rel_nl = tail:find("^.*\n")
		if rel_nl ~= nil then
			return tail:sub(rel_nl + 1), true
		end
		if win > 1 then
			local _, head_nl = chunk:sub(1, win - 1):find("^.*\n")
			nl = head_nl
		end
	else
		local _, head_nl = chunk:sub(1, end_pos):find("^.*\n")
		nl = head_nl
	end
	if nl ~= nil or size <= cap then
		local line = nl ~= nil and chunk:sub(nl + 1, end_pos)
			or (end_pos == n and chunk or chunk:sub(1, end_pos))
		return line, true
	end
	return nil, false
end

local function read_last_transcript_step(session_id)
	local path = PROFILE_ROOT .. "/brain/" .. session_id .. "/.system_generated/logs/transcript.jsonl"
	local st_ok, st = pcall(fs.stat, path)
	if not st_ok or type(st) ~= "table" or st.dir or st.size <= 0 then
		return nil
	end
	local size = st.size
	for i = 1, #TRANSCRIPT_TAIL_OPTS do
		local opts = TRANSCRIPT_TAIL_OPTS[i]
		local cap = opts.max_bytes
		local ok, chunk = pcall(fs.read, path, opts)
		if not ok or type(chunk) ~= "string" then
			return nil
		end
		local line, done = extract_last_line(chunk, size, cap)
		if done then
			if line == nil then
				return nil
			end
			local dec_ok, parsed = pcall(bcn.json.decode, line)
			if dec_ok and type(parsed) == "table" and not bcn.json.is_array(parsed) then
				return parsed
			end
			return nil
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
	if last_step == nil or last_step.type ~= "SYSTEM_MESSAGE" then
		return false
	end
	local content = last_step.content
	if type(content) ~= "string" then
		return true
	end
	return content:find(HIGH_PRIORITY_TAG, 1, true) ~= nil
		or content:find(LOW_PRIORITY_TAG, 1, true) == nil
end

local function has_live_disk_work_inner(session_id, subagent_call_set, background_task_set)
	if state.has_active_subagent(session_id, subagent_call_set) then
		return true
	end
	if state.has_live_background_tasks(session_id, background_task_set) then
		return true
	end
	if state.has_pending_reply(session_id) then
		return true
	end
	return false
end

function state.has_live_disk_work(session_id, subagent_call_set, background_task_set)
	local ok, busy = pcall(has_live_disk_work_inner, session_id, subagent_call_set, background_task_set)
	return ok and busy == true
end

return state
