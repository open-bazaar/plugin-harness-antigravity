-- Implement the public 0.4 Harness contract backed by the installed Antigravity ACP CLI.
local bcn = require "bcn"
local fs = require "bcn.fs"
local errors = require "errors"
local events = require "events"
local quota = require "quota"
local source_mod = require "source"
local state_mod = require "state"
local transport = require "transport"
local values = require "values"

local runtime_mod = {}

local EMPTY = values.EMPTY
local MAX_APPROVAL_DETAIL <const> = 4000
local DEFERRED_POLL_MS <const> = 1000
local DEFERRED_QUIET_MS <const> = 500
local POST_WORK_WAKE_GRACE_MS <const> = 3000
local DEFERRED_REPLY_TIMEOUT_MS <const> = 900000
local DEFAULT_STARTUP_TIMEOUT_S <const> = 60
local DEFAULT_SHUTDOWN_TIMEOUT_S <const> = 5
local DEFAULT_TURN_TIMEOUT_MS <const> = 600000
local DEFAULT_RECONCILE_TIMEOUT_MS <const> = 60000
local SESSION_CLOSE_TIMEOUT_MS <const> = 5000
local FORCE_CLOSE_WAIT_MS <const> = 500
local MCP_DISCOVERY_DELAY_MS <const> = 2000
local RPC_METHOD_NOT_FOUND <const> = -32601
local RPC_INVALID_PARAMS <const> = -32602

local STARTED_PAYLOAD = { type = "started", event_name = "session/prompt" }
local COMPLETED_PAYLOAD = { type = "completed", event_name = "session/prompt" }
local CANCELLED_PROMPT_PAYLOAD = { type = "cancelled", event_name = "session/prompt" }
local CANCELLED_REQUEST_PAYLOAD = { type = "cancelled", event_name = "session/cancel" }
local CANCELLED_OUTCOME = { outcome = { outcome = "cancelled" } }

local WATCH_CANDIDATES = {
	"AGENTS.md",
	"GEMINI.md",
	".agents/AGENTS.md",
	".agents/GEMINI.md",
	"~/.gemini/AGENTS.md",
	"~/.gemini/GEMINI.md",
	"~/.gemini/config/AGENTS.md",
	"~/.gemini/config/GEMINI.md",
}

local ACTION_KIND_MAP = {
	execute = "command_execution",
	edit = "file_change",
}

local function approval_action(tool, arguments)
	if tool.name == "call_mcp_tool" and type(arguments) == "table" then
		local server = values.nonempty_string(arguments.ServerName)
		local mcp_tool = values.nonempty_string(arguments.ToolName)
		if server ~= nil and mcp_tool ~= nil then
			return "mcp__" .. server .. "__" .. mcp_tool
		end
	end
	local kind = values.nonempty_string(tool.kind)
	if kind ~= nil then
		return ACTION_KIND_MAP[kind] or kind
	end
	return "tool_permission"
end

local function approval_details(params, tool, arguments, action)
	-- Copy the top-level table so mutating approval fields never mutates
	-- copy-on-write strip_nulls(params) / packet.params.
	local details = values.copy_shallow(bcn.json.strip_nulls(params))
	local kind = tool.kind
	local name = tool.name
	local title = tool.title
	local has_args = type(arguments) == "table"
	if kind == "execute" then
		if details.command == nil then
			local command = has_args and arguments.CommandLine or nil
			local trimmed_cmd = type(command) == "string" and bcn.text.trim(command) or ""
			if trimmed_cmd == "" and type(title) == "string" then
				trimmed_cmd = bcn.text.trim(title)
			end
			if trimmed_cmd ~= "" then
				details.command = values.truncate_chars(trimmed_cmd, MAX_APPROVAL_DETAIL, "…")
			end
		end
		if details.cwd == nil then
			local cwd = has_args and arguments.Cwd or nil
			local trimmed_cwd = type(cwd) == "string" and bcn.text.trim(cwd) or ""
			if trimmed_cwd ~= "" then
				details.cwd = trimmed_cwd
			end
		end
		if details.reason == nil then
			local summary = has_args and arguments.toolSummary or nil
			if type(summary) == "string" then
				local trimmed = bcn.text.trim(summary)
				if trimmed ~= "" and trimmed ~= details.command then
					details.reason = values.truncate_chars(trimmed, MAX_APPROVAL_DETAIL, "…")
				end
			end
		end
		return details
	end

	if details.reason == nil and type(title) == "string" then
		local trimmed_title = bcn.text.trim(title)
		if trimmed_title ~= "" then
			details.reason = values.truncate_chars(trimmed_title, MAX_APPROVAL_DETAIL, "…")
		end
	end
	local raw_input = nil
	if name == "call_mcp_tool" then
		if details.tool_name == nil then
			details.tool_name = action
		end
		if details.tool_input == nil and has_args then
			raw_input = values.opt(arguments.Arguments)
			if raw_input == nil then
				raw_input = arguments
			end
		end
	else
		if details.tool_name == nil and type(name) == "string" then
			local trimmed_name = bcn.text.trim(name)
			if trimmed_name ~= "" then
				details.tool_name = trimmed_name
			end
		end
		if details.tool_input == nil then
			raw_input = arguments
		end
	end
	if raw_input ~= nil then
		local ok, encoded = pcall(bcn.json.encode, raw_input)
		if ok and type(encoded) == "string" and encoded ~= "" then
			details.tool_input = values.truncate_chars(encoded, MAX_APPROVAL_DETAIL, "…")
		end
	end
	return details
end

local function attachment_block(attachment)
	local path = tostring(attachment.path or "")
	local mime = values.nonempty_string(attachment.media_type)
	if mime == nil then
		local guessed = bcn.mime.type(path)
		if guessed ~= "" then
			mime = guessed
		else
			mime = "application/octet-stream"
		end
	end
	local data = fs.read(path)
	if values.starts_with(mime, "image/") then
		return {
			type = "image",
			mimeType = mime,
			data = bcn.base64.encode(data, "standard"),
		}
	end
	local resource = {
		uri = bcn.path.to_file_uri(path),
		mimeType = mime,
	}
	if values.starts_with(mime, "text/") then
		resource.text = data
	else
		resource.blob = bcn.base64.encode(data, "standard")
	end
	return {
		type = "resource",
		resource = resource,
	}
end

local function extract_background_task_id(output)
	local text = nil
	if type(output) == "string" then
		text = output
	elseif type(output) == "table" and type(output.output) == "string" then
		text = output.output
	end
	if text == nil then
		return nil
	end
	return text:match("Tool is running as a background task with task id:%s*(%S+)")
end

local Turn = {}
Turn.__index = Turn

local function new_turn(connection, turn, stream_id, timeout_ms)
	return setmetatable({
		connection = connection,
		id = turn.id,
		session_id = turn.session_id,
		stream_id = stream_id,
		timeout_ms = timeout_ms,
		events = events.new_turn_events(connection.usage),
		attached = false,
		buffered = {},
		eof_sent = false,
		pending = {}, -- request_id -> true
		pending_count = 0,
		replies = {}, -- request_id -> packet
		finished = false,
		completed = false,
		cancel_requested = false,
		prompt_settled = false,
		settled_reason = nil,
		settled_packet = nil,
		settle_running = false,
		settle_co = nil,
		wake_flag = false,
		post_settle_reply_open = false,
		post_work_grace_deadline_ms = nil,
		quiet_deadline_ms = nil,
		reply_inactivity_deadline_ms = nil,
	}, Turn)
end

function Turn:send_raw(event)
	bcn.send(self.connection.owner.agent_address, "turn_event", self.stream_id, event)
end

function Turn:attach(model)
	self:send_raw(self:build_event(STARTED_PAYLOAD, "session/prompt", nil))
	if model ~= nil then
		self:send_raw(self:build_event({ type = "model.updated", model = model }, "session/prompt", nil))
	end
	self.attached = true
	if #self.buffered > 0 then
		local buf = self.buffered
		self.buffered = {}
		for i = 1, #buf do
			self:send_raw(buf[i])
		end
	end
	if self.finished and not self.eof_sent then
		self.eof_sent = true
		self:send_raw(nil)
	end
end

function Turn:build_event(payload, event_name, raw)
	return {
		session_id = self.connection.session.id,
		provider_session_id = self.connection.session.provider_thread_id,
		turn_id = self.id,
		provider = "antigravity",
		provider_event = event_name,
		occurred_at_ms = bcn.now(),
		payload = payload,
		raw = raw,
	}
end

function Turn:emit(payload, event_name, raw)
	local ev = self:build_event(payload, event_name, raw)
	if self.attached then
		self:send_raw(ev)
	else
		self.buffered[#self.buffered + 1] = ev
	end
end

function Turn:wake_settle()
	self.wake_flag = true
	local co = self.settle_co
	if co ~= nil then
		self.settle_co = nil
		bcn.wakeup(co)
	end
end

function Turn:finish(payload, packet)
	if self.finished then
		return
	end
	self.finished = true
	self.completed = (payload.type == "completed")
	self:wake_settle()
	self:emit(payload, payload.event_name, packet ~= nil and bcn.json.strip_nulls(packet) or nil)
	if self.attached and not self.eof_sent then
		self.eof_sent = true
		self:send_raw(nil)
	end
	if self.connection.turn == self and self.connection.source ~= nil then
		self.connection.source:set_turn_id(nil)
	end
end

function Turn:close()
	self.cancel_requested = true
	self:wake_settle()
	if not self.finished then
		if self.pending_count > 0 or self.prompt_settled then
			if self.connection.process ~= nil and self.connection.process:is_running() then
				pcall(self.connection.process.send, self.connection.process, {
					jsonrpc = "2.0",
					method = "session/cancel",
					params = { sessionId = self.connection.session.provider_thread_id },
				})
			end
		end
		if self.prompt_settled and self.pending_count == 0 then
			self:finish(CANCELLED_REQUEST_PAYLOAD, self.settled_packet)
			return
		end
		if self.attached and not self.eof_sent then
			self.eof_sent = true
			self:send_raw(nil)
		end
	end
end

function Turn:on_prompt_submitted(identifier)
	if not self.pending[identifier] then
		self.pending[identifier] = true
		self.pending_count = self.pending_count + 1
	end
	self.prompt_settled = false
	self.settled_reason = nil
	self.settled_packet = nil
	self.post_settle_reply_open = false
	self.post_work_grace_deadline_ms = nil
	self.quiet_deadline_ms = nil
	self.reply_inactivity_deadline_ms = nil
	self:wake_settle()
end

function Turn:handle_update(update, event_name, packet)
	local is_tool_event = (event_name == "tool_call" or event_name == "tool_call_update")
	local had_outliving = self.prompt_settled and is_tool_event and self.events:has_outliving_tools() or false
	local ev1, ev2 = self.events:update(update)
	if ev1 ~= nil then
		local raw = bcn.json.strip_nulls(packet)
		self:emit(ev1, event_name, raw)
		if ev2 ~= nil then
			self:emit(ev2, event_name, raw)
		end
	end
	if is_tool_event then
		local call_id = update.toolCallId
		if call_id ~= nil and self.events.subagent_calls[call_id] then
			self.connection.subagent_calls[call_id] = true
		end
	end
	if not self.prompt_settled then
		return
	end
	local now = bcn.monotonic_ms()
	if event_name == "agent_message_chunk" or event_name == "agent_thought_chunk" then
		local content = update.content
		if type(content) == "table" and values.nonempty_string(content.text) ~= nil then
			if self.events.trailing_error ~= nil then
				self.post_settle_reply_open = false
				self.post_work_grace_deadline_ms = nil
				self.quiet_deadline_ms = now + DEFERRED_QUIET_MS
			else
				self.post_settle_reply_open = true
				self.quiet_deadline_ms = nil
				self.post_work_grace_deadline_ms = nil
				self.reply_inactivity_deadline_ms = now + DEFERRED_REPLY_TIMEOUT_MS
			end
		end
	elseif event_name == "usage_update" then
		self.post_settle_reply_open = false
		self.reply_inactivity_deadline_ms = nil
		self.post_work_grace_deadline_ms = nil
		self.quiet_deadline_ms = now + DEFERRED_QUIET_MS
	elseif is_tool_event then
		local now_outliving = self.events:has_outliving_tools()
		if now_outliving then
			self.quiet_deadline_ms = nil
			self.post_work_grace_deadline_ms = nil
			self.reply_inactivity_deadline_ms = nil
		elseif had_outliving and not now_outliving then
			self.post_work_grace_deadline_ms = now + POST_WORK_WAKE_GRACE_MS
			self.quiet_deadline_ms = nil
		elseif event_name == "tool_call" then
			self.post_settle_reply_open = true
			self.quiet_deadline_ms = nil
			self.post_work_grace_deadline_ms = nil
			self.reply_inactivity_deadline_ms = now + DEFERRED_REPLY_TIMEOUT_MS
		end
	end
	self:wake_settle()
end

function Turn:note_approval_resolved()
	if self.prompt_settled and not self.finished then
		local now = bcn.monotonic_ms()
		self.post_settle_reply_open = true
		self.quiet_deadline_ms = nil
		self.post_work_grace_deadline_ms = nil
		self.reply_inactivity_deadline_ms = now + DEFERRED_REPLY_TIMEOUT_MS
		self:wake_settle()
	end
end

function Turn:still_settling()
	return not self.finished
		and not self.cancel_requested
		and self.prompt_settled
		and self.pending_count == 0
end

function Turn:wait_or_wake(delay_ms)
	if self.wake_flag then
		return
	end
	local co = coroutine.running()
	self.settle_co = co
	bcn.sleep(math.max(1, delay_ms), co)
	if self.settle_co == co then
		self.settle_co = nil
	end
end

function Turn:settle_loop()
	local deferred = false
	local saw_subagents = false
	local ok, err = pcall(function()
		while self:still_settling() do
			self.wake_flag = false
			local packet = self.settled_packet
			local reason = self.settled_reason

			local has_open_tools = self.events:has_outliving_tools()
			local has_incoming = self.connection.process:has_incoming()
			local has_subagents = state_mod.has_active_subagent(
				self.connection.session.provider_thread_id,
				self.events.subagent_calls
			)
			if not self:still_settling() then
				return
			end
			if has_subagents then
				saw_subagents = true
			elseif saw_subagents then
				saw_subagents = false
				if self.post_work_grace_deadline_ms == nil then
					self.post_work_grace_deadline_ms = bcn.monotonic_ms() + POST_WORK_WAKE_GRACE_MS
				end
			end

			if has_open_tools or has_incoming or has_subagents then
				deferred = true
				self.reply_inactivity_deadline_ms = nil
				self:wait_or_wake(DEFERRED_POLL_MS)
			elseif reason == "refusal" then
				local message = self.events.trailing_error or "Antigravity stopped the turn with refusal"
				self:finish({
					type = "failed",
					event_name = "session/prompt",
					failure = {
						reason = "execution",
						message = message,
						needs_reconciliation = false,
						code = "refusal",
					},
				}, packet)
				return
			elseif self.events.trailing_error ~= nil then
				local now = bcn.monotonic_ms()
				if deferred and self.quiet_deadline_ms ~= nil and now < self.quiet_deadline_ms then
					self:wait_or_wake(self.quiet_deadline_ms - now)
				else
					self:finish({
						type = "failed",
						event_name = "session/prompt",
						failure = {
							reason = "execution",
							message = self.events.trailing_error,
							needs_reconciliation = false,
						},
					}, packet)
					return
				end
			else
				local now = bcn.monotonic_ms()
				local pending_reply = state_mod.has_pending_reply(self.connection.session.provider_thread_id)
				if not self:still_settling() then
					return
				end
				if self.post_settle_reply_open or pending_reply then
					deferred = true
					if self.reply_inactivity_deadline_ms == nil then
						self.reply_inactivity_deadline_ms = now + DEFERRED_REPLY_TIMEOUT_MS
					end
					local remaining = self.reply_inactivity_deadline_ms - now
					if remaining > 0 then
						self:wait_or_wake(math.min(DEFERRED_POLL_MS, remaining))
					else
						self:finish(COMPLETED_PAYLOAD, packet)
						return
					end
				elseif self.post_work_grace_deadline_ms ~= nil then
					local remaining = self.post_work_grace_deadline_ms - now
					if remaining > 0 then
						deferred = true
						self:wait_or_wake(math.min(DEFERRED_POLL_MS, remaining))
					else
						self.post_work_grace_deadline_ms = nil
					end
				elseif self.quiet_deadline_ms ~= nil then
					local remaining = self.quiet_deadline_ms - now
					if remaining > 0 then
						deferred = true
						self:wait_or_wake(remaining)
					else
						self.quiet_deadline_ms = nil
					end
				elseif not self.wake_flag then
					self:finish(COMPLETED_PAYLOAD, packet)
					return
				end
			end
		end
	end)
	if not ok then
		bcn.log.error("Antigravity deferred turn settlement failed: %s", tostring(err))
		if self:still_settling() then
			self:finish(COMPLETED_PAYLOAD, self.settled_packet)
		end
	end
	self.settle_running = false
end

function Turn:start_settle()
	if self.settle_running then
		self:wake_settle()
		return
	end
	self.settle_running = true
	bcn.fork(function()
		self:settle_loop()
	end)
end

function Turn:reply(identifier, packet)
	if self.pending[identifier] then
		self.pending[identifier] = nil
		self.pending_count = self.pending_count - 1
	end
	self.replies[identifier] = packet
	if type(packet.result) == "table" then
		local usage = packet.result.usage
		if type(usage) == "table" then
			self:emit(self.connection.usage:account(usage), "session/prompt", bcn.json.strip_nulls(packet))
		end
	end
	if self.pending_count > 0 then
		return
	end

	local k1, r1 = next(self.replies)
	local final
	if next(self.replies, k1) == nil then
		final = r1
	else
		local keys = {}
		for k in pairs(self.replies) do
			keys[#keys + 1] = k
		end
		table.sort(keys)
		local first = keys[1]
		final = self.replies[first]
		for i = #keys, 1, -1 do
			local k = keys[i]
			local r = self.replies[k]
			if k == first or type(r.error) ~= "table" or r.error.code ~= RPC_INVALID_PARAMS then
				final = r
				break
			end
		end
	end
	if type(final.error) == "table" then
		self:finish({
			type = "failed",
			event_name = "session/prompt",
			failure = {
				reason = "execution",
				message = final.error.message,
				needs_reconciliation = false,
				code = final.error.code,
			},
		}, final)
		return
	end

	local val = transport.packet_value(final)
	local reason = values.opt(val.stopReason)
	if reason == "end_turn" then
		if self.cancel_requested then
			self:finish(CANCELLED_PROMPT_PAYLOAD, final)
			return
		end
		self.prompt_settled = true
		self.settled_reason = "end_turn"
		self.settled_packet = final
		self:start_settle()
	elseif reason == "cancelled" then
		self:finish(CANCELLED_PROMPT_PAYLOAD, final)
	elseif reason == "refusal" then
		self:finish({
			type = "failed",
			event_name = "session/prompt",
			failure = {
				reason = "execution",
				message = self.events.trailing_error or "Antigravity stopped the turn with refusal",
				needs_reconciliation = false,
				code = "refusal",
			},
		}, final)
	elseif reason == "max_tokens" or reason == "max_turn_requests" then
		self:finish({
			type = "failed",
			event_name = "session/prompt",
			failure = {
				reason = "execution",
				message = "Antigravity stopped the turn with " .. reason,
				needs_reconciliation = false,
				code = reason,
			},
		}, final)
	else
		self:finish({
			type = "failed",
			event_name = "session/prompt",
			failure = {
				reason = "protocol",
				message = "Unrecognized Antigravity stop reason: " .. tostring(reason),
				needs_reconciliation = false,
			},
		}, final)
	end
end

local Connection = {}
Connection.__index = Connection

local function new_connection(owner, request, session, usage)
	return setmetatable({
		owner = owner,
		request = request,
		session = session,
		usage = usage,
		process = nil,
		source = nil,
		turn = nil,
		model = nil,
		subagent_calls = {}, -- toolCallId -> true
		active_commands = {}, -- toolCallId -> true
		background_task_ids = {}, -- task_id -> true
		watch_stopped = false,
		watcher = nil,
		close_started = false,
		close_done = false,
		close_forced = false,
		close_waiters = {},
	}, Connection)
end

function Connection:observe_tool(update)
	local call_id = values.nonempty_string(update.toolCallId)
	if call_id == nil then
		return
	end
	local name = update.name
	local kind = update.kind
	local status = update.status
	local is_exec = (name == "run_command" or name == "schedule" or kind == "execute")
	if status == "in_progress" and is_exec then
		self.active_commands[call_id] = true
	elseif status == "completed" or status == "failed" then
		self.active_commands[call_id] = nil
		if status == "completed" then
			local bg_id = extract_background_task_id(update.rawOutput)
			if bg_id ~= nil then
				self.background_task_ids[bg_id] = true
			end
		end
	end
end

function Connection:receive(packet)
	local turn = self.turn
	if packet.method == "session/update" then
		local params = packet.params
		if type(params) ~= "table" or params.sessionId ~= self.session.provider_thread_id then
			return
		end
		local update = params.update
		if type(update) ~= "table" then
			return
		end
		local event_name = update.sessionUpdate
		if event_name == "tool_call" or event_name == "tool_call_update" then
			self:observe_tool(update)
		elseif event_name == "config_option_update" then
			self.model = events.current_option(update, "model") or self.model
		end
		if turn ~= nil and not turn.finished then
			turn:handle_update(update, event_name, packet)
		end
	elseif turn ~= nil
		and not turn.finished
		and values.opt(packet.method) == nil
		and values.is_int(packet.id)
		and turn.pending[packet.id] then
		turn:reply(packet.id, packet)
	end
end

function Connection:answer(packet)
	if packet.method ~= "session/request_permission" then
		error(errors.rpc("ACP client method is unavailable: " .. tostring(packet.method), RPC_METHOD_NOT_FOUND), 0)
	end
	local params = packet.params
	local turn = self.turn
	if turn == nil
		or turn.cancel_requested
		or (turn.finished and not turn.completed)
		or type(params) ~= "table"
		or params.sessionId ~= self.session.provider_thread_id then
		return CANCELLED_OUTCOME
	end

	local raw_options = params.options
	if type(raw_options) ~= "table" or not bcn.json.is_array(raw_options) then
		return CANCELLED_OUTCOME
	end
	local options = {}
	for i = 1, #raw_options do
		local opt_item = raw_options[i]
		if type(opt_item) == "table"
			and type(opt_item.kind) == "string"
			and type(opt_item.optionId) == "string" then
			options[opt_item.kind] = opt_item.optionId
		end
	end
	local allow = {}
	local allowed_scopes = {}
	if options.allow_once ~= nil then
		allow.once = options.allow_once
		allowed_scopes[#allowed_scopes + 1] = "once"
	end
	if options.allow_always ~= nil then
		allow.always = options.allow_always
		allowed_scopes[#allowed_scopes + 1] = "always"
	end
	local reject = options.reject_once or options.reject_always
	local choice = reject
	if #allowed_scopes > 0 then
		local raw_tool = params.toolCall
		local tool = type(raw_tool) == "table" and raw_tool or EMPTY
		local raw_input = tool.rawInput
		local raw_args = tool.args
		local arguments = (type(raw_input) == "table" and not bcn.json.is_array(raw_input)) and raw_input
			or ((type(raw_args) == "table" and not bcn.json.is_array(raw_args)) and raw_args or nil)
		local action = approval_action(tool, arguments)
		local details = approval_details(params, tool, arguments, action)
		local active_before = not turn.finished
		local ok, result = pcall(bcn.call, self.owner.agent_address, "request_approval", {
			request_id = tostring(packet.id),
			session_id = self.session.id,
			turn_id = turn.id,
			action = action,
			details = details,
			allowed_scopes = bcn.json.array(allowed_scopes),
			created_at_ms = bcn.now(),
		}, turn.timeout_ms)
		if not ok then
			bcn.log.error("Could not handle Antigravity permission request %s: %s", tostring(packet.id), tostring(result))
			return CANCELLED_OUTCOME
		end
		if turn.cancel_requested or (active_before and turn.finished) then
			return CANCELLED_OUTCOME
		end
		if type(result) == "table" and result.decision == "approved" then
			local scope = values.opt(result.scope) or "once"
			choice = allow[scope] or reject
		end
	end
	if choice == nil then
		return CANCELLED_OUTCOME
	end
	turn:note_approval_resolved()
	return { outcome = { outcome = "selected", optionId = choice } }
end

function Connection:disconnected(err)
	if self.turn ~= nil and not self.turn.finished then
		local is_proto = errors.is(err, "ProtocolError")
		self.turn:finish({
			type = "failed",
			event_name = "acp.disconnected",
			failure = {
				reason = is_proto and "protocol" or "connection_lost",
				message = errors.message(err),
				needs_reconciliation = true,
			},
		}, nil)
	end
end

function Connection:submit(turn, prompt)
	local id = self.process:request_id()
	turn:on_prompt_submitted(id)
	local ok, err = pcall(self.process.send, self.process, {
		jsonrpc = "2.0",
		id = id,
		method = "session/prompt",
		params = {
			sessionId = self.session.provider_thread_id,
			prompt = bcn.json.array(prompt),
		},
	})
	if ok then
		return
	end
	if turn.pending[id] then
		turn.pending[id] = nil
		turn.pending_count = turn.pending_count - 1
	end
	if errors.is(err, "NotSent") then
		error(err, 0)
	end
	self:disconnected(err)
end

function Connection:signal_close_done()
	if self.close_done then
		return
	end
	self.close_done = true
	local waiters = self.close_waiters
	self.close_waiters = {}
	for i = 1, #waiters do
		local w = waiters[i]
		if w.waiting then
			w.waiting = false
			bcn.wakeup(w.co)
		end
	end
end

function Connection:wait_close(wait_ms)
	if self.close_done then
		return true
	end
	if wait_ms ~= nil and wait_ms <= 0 then
		return false
	end
	local co = coroutine.running()
	local state = { co = co, waiting = true }
	self.close_waiters[#self.close_waiters + 1] = state
	if not self.close_done then
		if wait_ms ~= nil then
			bcn.sleep(wait_ms, co)
		else
			bcn.wait(co)
		end
	end
	state.waiting = false
	return self.close_done
end

function Connection:force_close()
	self.close_forced = true
	if self.process ~= nil then
		self.process:close(0, false)
		self.process:force_kill()
	end
end

function Connection:close(timeout_ms, wait)
	self.owner:stop_watch(self)
	if self.turn ~= nil then
		self.turn.cancel_requested = true
		self.turn:wake_settle()
	end
	if self.process == nil then
		self:signal_close_done()
		return true
	end
	if not self.close_started then
		self.close_started = true
		local budget = timeout_ms
		local proc = self.process
		local provider_thread_id = self.session.provider_thread_id
		bcn.fork(function()
			pcall(function()
				local deadline = bcn.monotonic_ms() + budget
				if not self.close_forced and budget > 0 and proc:is_running() and provider_thread_id ~= nil then
					local close_budget = math.min(budget, SESSION_CLOSE_TIMEOUT_MS)
					pcall(proc.request, proc, "session/close", {
						sessionId = provider_thread_id,
					}, close_budget)
				end
				local remaining = self.close_forced and 0 or math.max(0, deadline - bcn.monotonic_ms())
				proc:close(remaining, false)
				if self.close_forced then
					proc:force_kill()
				end
				proc:wait_close(nil)
			end)
			self:signal_close_done()
		end)
	end
	if wait ~= false then
		return self:wait_close(timeout_ms)
	end
	return self.close_done
end

local AntigravityHarness = {}
AntigravityHarness.__index = AntigravityHarness

function runtime_mod.new(input, options)
	options = options or {}
	local startup_sec = tonumber(input.startup_timeout) or DEFAULT_STARTUP_TIMEOUT_S
	local shutdown_sec = tonumber(input.shutdown_timeout) or DEFAULT_SHUTDOWN_TIMEOUT_S
	return setmetatable({
		input = input,
		agent_address = ".agent." .. input.agent_id,
		startup_timeout_ms = values.clamp_timeout_ms(startup_sec * 1000, DEFAULT_STARTUP_TIMEOUT_S * 1000),
		shutdown_timeout_ms = values.clamp_timeout_ms(shutdown_sec * 1000, DEFAULT_SHUTDOWN_TIMEOUT_S * 1000),
		model = values.nonempty_string(options.model),
		effort = values.nonempty_string(options.effort),
		api_key = values.nonempty_string(options.api_key),
		sessions = {}, -- session_id -> Connection
		closing = {}, -- list of closing Connection objects
		stopping = false,
	}, AntigravityHarness)
end

function AntigravityHarness:stop_watch(connection)
	if connection == nil then
		return
	end
	connection.watch_stopped = true
	local watcher = connection.watcher
	connection.watcher = nil
	if watcher ~= nil then
		pcall(watcher.close, watcher)
	end
end

local function resolve_watch_path(ws_base, candidate)
	if ws_base == nil or candidate:sub(1, 2) == "~/" then
		return candidate
	end
	return bcn.path.join(ws_base, candidate)
end

function AntigravityHarness:start_watch(session_id, connection)
	local ws_base = type(connection.request) == "table" and values.nonempty_string(connection.request.workspace) or nil
	local paths = table.create(#WATCH_CANDIDATES)
	for i = 1, #WATCH_CANDIDATES do
		paths[i] = resolve_watch_path(ws_base, WATCH_CANDIDATES[i])
	end
	local ok, watcher = pcall(fs.watch, paths)
	if not ok or watcher == nil then
		return
	end
	if connection.watch_stopped or self.stopping then
		pcall(watcher.close, watcher)
		return
	end
	connection.watcher = watcher
	bcn.fork(function()
		while not connection.watch_stopped and not self.stopping do
			local next_ok, path, kind = pcall(watcher.next, watcher)
			if not next_ok or path == nil then
				break
			end
			if kind ~= "error" and not connection.watch_stopped and not self.stopping then
				bcn.send(self.agent_address, "harness_expire", session_id)
			end
		end
		pcall(watcher.close, watcher)
		if connection.watcher == watcher then
			connection.watcher = nil
		end
	end)
end

function AntigravityHarness:close_connection(connection, timeout_ms)
	if connection == nil then
		return true
	end
	local track = not connection.close_started and connection.process ~= nil
	local done = connection:close(timeout_ms, false)
	if track then
		self.closing[#self.closing + 1] = connection
	end
	return done
end

function AntigravityHarness:prune_closing()
	local closing = self.closing
	local w = 0
	for i = 1, #closing do
		local conn = closing[i]
		if not conn.close_done then
			w = w + 1
			closing[w] = conn
		end
	end
	for i = w + 1, #closing do
		closing[i] = nil
	end
end

local function apply_config_option(proc, session_id, configured, key, value, remaining)
	if value == nil or events.current_option(configured, key) == value then
		return configured
	end
	configured = proc:request("session/set_config_option", {
		sessionId = session_id,
		configId = key,
		value = value,
	}, remaining())
	if events.current_option(configured, key) ~= value then
		error(errors.protocol("Antigravity did not select " .. key .. "=" .. tostring(value)), 0)
	end
	return configured
end

function AntigravityHarness:open(request, session, usage, timeout_ms)
	local args = { "acp", "--process-per-session" }
	if request.sandbox_policy == "workspace-write" then
		args[#args + 1] = "--sandbox"
	elseif request.sandbox_policy == "danger-full-access" then
		args[#args + 1] = "--dangerously-skip-permissions"
	end
	local env = values.copy_shallow(request.environment)
	if self.api_key ~= nil then
		env.GEMINI_API_KEY = self.api_key
	end

	local budget = math.min(timeout_ms, self.startup_timeout_ms)
	local deadline = bcn.monotonic_ms() + budget
	local function remaining()
		local rem = deadline - bcn.monotonic_ms()
		if rem <= 0 then
			error(errors.timeout("Antigravity startup timed out"), 0)
		end
		return rem
	end

	local connection = new_connection(self, request, session, usage)
	local ok, err = pcall(function()
		local source = source_mod.new({
			agent_id = self.input.agent_id,
			harness = "antigravity",
			session_id = session.id,
			provider_session_id = session.provider_thread_id,
		})
		connection.source = source
		local proc = transport.start({
			args = args,
			cwd = request.workspace,
			env = env,
			timeout_ms = remaining(),
			source = source,
			receive = function(packet)
				connection:receive(packet)
			end,
			answer = function(packet)
				return connection:answer(packet)
			end,
			disconnected = function(disc_err)
				connection:disconnected(disc_err)
			end,
		})
		connection.process = proc

		local initialized = proc:request("initialize", {
			protocolVersion = 1,
			clientCapabilities = {},
			clientInfo = {
				name = "bazaar-contrib-antigravity",
				version = bcn.instance.version,
			},
		}, remaining())
		if initialized.protocolVersion ~= 1 then
			error(errors.protocol("Antigravity did not negotiate ACP v1"), 0)
		end

		local params = {
			cwd = tostring(request.workspace),
			mcpServers = bcn.json.array({}),
		}
		if type(request.instructions) == "table" and #request.instructions > 0 then
			local caps = initialized.agentCapabilities
			local meta = type(caps) == "table" and caps._meta or nil
			local native = type(meta) == "table" and meta.antigravity or nil
			local sys_prompt = type(native) == "table" and native.systemPrompt or nil
			if type(sys_prompt) ~= "table" or sys_prompt.append ~= true then
				error(errors.protocol("Antigravity cannot append BCN session instructions"), 0)
			end
			local parts = table.create(#request.instructions)
			for i = 1, #request.instructions do
				parts[i] = tostring(request.instructions[i])
			end
			params._meta = {
				antigravity = {
					systemPrompt = {
						append = table.concat(parts, "\n\n"),
					},
				},
			}
		end

		local configured
		if values.nonempty_string(session.provider_thread_id) == nil then
			configured = proc:request("session/new", params, remaining())
			local sid = values.nonempty_string(configured.sessionId)
			if sid == nil then
				error(errors.protocol("Antigravity session/new missing sessionId"), 0)
			end
			session = { id = session.id, provider_thread_id = sid }
			connection.session = session
			source:set_provider_session_id(sid)
			-- agy discovers globally configured MCP tools after session/new.
			local rem = remaining()
			bcn.sleep(math.min(MCP_DISCOVERY_DELAY_MS, rem))
		else
			params.sessionId = session.provider_thread_id
			configured = proc:request("session/resume", params, remaining())
		end

		local provider_sid = connection.session.provider_thread_id
		configured = apply_config_option(proc, provider_sid, configured, "model", self.model, remaining)
		configured = apply_config_option(proc, provider_sid, configured, "thought_level", self.effort, remaining)
		connection.model = events.current_option(configured, "model")
		self:start_watch(connection.session.id, connection)
	end)
	if not ok then
		self:stop_watch(connection)
		if connection.process ~= nil then
			pcall(connection.process.close, connection.process, self.shutdown_timeout_ms)
		end
		error(err, 0)
	end
	return connection
end

function AntigravityHarness:start_session(request, timeout_ms)
	local budget = values.clamp_timeout_ms(timeout_ms, DEFAULT_TURN_TIMEOUT_MS)
	local previous = self.sessions[request.id]
	self.sessions[request.id] = nil
	if previous ~= nil then
		self:close_connection(previous, budget)
		previous:wait_close(budget)
	end
	self:prune_closing()

	local ok, conn = pcall(self.open, self, request, { id = request.id }, events.new_usage(), budget)
	if not ok then
		return {
			status = "failed",
			failure = errors.failure(conn),
		}
	end
	self.sessions[request.id] = conn
	return {
		status = "confirmed",
		value = conn.session,
	}
end

function AntigravityHarness:reconcile_session(session, turn, stream_id, _has_approval, timeout_ms)
	local budget = values.clamp_timeout_ms(timeout_ms, DEFAULT_RECONCILE_TIMEOUT_MS)
	local connection = self.sessions[session.id]
	if connection == nil then
		return {
			status = "failed",
			failure = {
				reason = "unavailable",
				message = "No Antigravity session owns this request",
				needs_reconciliation = false,
			},
		}
	end
	local active = connection.turn
	if turn ~= nil or (active ~= nil and not active.finished) then
		if turn ~= nil
			and active ~= nil
			and active.id == turn.id
			and not active.finished
			and connection.process ~= nil
			and connection.process:is_running() then
			active.stream_id = stream_id
			return {
				status = "confirmed",
				value = {
					session = connection.session,
					has_stream = true,
				},
			}
		end
		return {
			status = "failed",
			failure = {
				reason = "state_mismatch",
				message = "Antigravity cannot recover an unconfirmed turn after disconnecting",
				needs_reconciliation = false,
			},
		}
	end
	if connection.process == nil or not connection.process:is_running() then
		self:close_connection(connection, budget)
		connection:wait_close(budget)
		local ok, reopened = pcall(self.open, self, connection.request, connection.session, connection.usage, budget)
		if not ok then
			return {
				status = "failed",
				failure = errors.failure(reopened),
			}
		end
		connection = reopened
		self.sessions[session.id] = connection
	end
	return {
		status = "confirmed",
		value = {
			session = connection.session,
			has_stream = false,
		},
	}
end

function AntigravityHarness:start_turn(session, turn, stream_id, timeout_ms)
	local budget = values.clamp_timeout_ms(timeout_ms, DEFAULT_TURN_TIMEOUT_MS)
	local connection = self.sessions[session.id]
	if connection == nil or connection.process == nil or not connection.process:is_running() then
		return { unavailable = true, message = "The Antigravity ACP session is unavailable" }
	end
	if connection.turn ~= nil and not connection.turn.finished then
		return { unavailable = true, message = "The Antigravity session already owns an active turn" }
	end

	local stream = new_turn(connection, turn, stream_id, budget)
	local attachments = type(turn.attachments) == "table" and turn.attachments or nil
	local prompt = table.create(1 + (attachments ~= nil and #attachments or 0))
	prompt[1] = { type = "text", text = tostring(turn.input_text or "") }
	if attachments ~= nil then
		for i = 1, #attachments do
			local ok, block = pcall(attachment_block, attachments[i])
			if not ok then
				stream.attached = true
				stream:finish({
					type = "failed",
					event_name = "attachment.read",
					failure = {
						reason = "execution",
						message = errors.message(block),
						needs_reconciliation = false,
					},
				}, nil)
				return { ok = true }
			end
			prompt[#prompt + 1] = block
		end
	end

	connection.turn = stream
	if connection.source ~= nil then
		connection.source:set_turn_id(turn.id)
	end
	local submit_ok, submit_err = pcall(connection.submit, connection, stream, prompt)
	if not submit_ok then
		stream.finished = true
		if connection.turn == stream then
			connection.turn = nil
		end
		if connection.source ~= nil then
			connection.source:set_turn_id(nil)
		end
		if errors.is(submit_err, "NotSent") then
			return { unavailable = true, message = errors.message(submit_err) }
		end
		error(submit_err, 0)
	end
	stream:attach(connection.model)
	return { ok = true }
end

function AntigravityHarness:close_turn(session_id, stream_id)
	local connection = self.sessions[session_id]
	if connection == nil or connection.turn == nil then
		return
	end
	if stream_id ~= nil and connection.turn.stream_id ~= stream_id then
		return
	end
	connection.turn:close()
end

function AntigravityHarness:steer_turn(session, turn, input_text)
	local connection = self.sessions[session.id]
	if connection == nil or connection.process == nil or not connection.process:is_running() then
		return false
	end
	local stream = connection.turn
	if stream == nil
		or stream.id ~= turn.id
		or stream.finished
		or stream.cancel_requested
		or connection.process:has_incoming() then
		return false
	end
	local ok = pcall(connection.submit, connection, stream, { { type = "text", text = input_text } })
	return ok
end

function AntigravityHarness:has_background_job(session)
	local connection = self.sessions[session.id]
	if connection == nil or connection.process == nil or not connection.process:is_running() then
		return false
	end
	if connection.process:has_incoming()
		or (connection.turn ~= nil and not connection.turn.finished)
		or next(connection.active_commands) ~= nil then
		return true
	end
	return state_mod.has_live_disk_work(
		connection.session.provider_thread_id,
		connection.subagent_calls,
		connection.background_task_ids
	)
end

function AntigravityHarness:stop_session(session, timeout_ms)
	local budget = values.clamp_timeout_ms(timeout_ms, self.shutdown_timeout_ms)
	local connection = self.sessions[session.id]
	self.sessions[session.id] = nil
	if connection ~= nil then
		if not self:close_connection(connection, budget) and not connection:wait_close(budget) then
			bcn.log.warning("Antigravity session %s cleanup continues in the background", tostring(session.id))
		end
		session = connection.session
	end
	self:prune_closing()
	return { status = "confirmed", value = session }
end

function AntigravityHarness:read_quota(timeout_ms)
	if self.api_key ~= nil then
		return nil
	end
	return quota.read_account_quota(self.input.workspace, timeout_ms or self.startup_timeout_ms)
end

function AntigravityHarness:close()
	if self.stopping then
		return
	end
	self.stopping = true
	local deadline = bcn.monotonic_ms() + self.shutdown_timeout_ms
	local sessions = self.sessions
	self.sessions = {}
	for _, connection in pairs(sessions) do
		local remaining = math.max(0, deadline - bcn.monotonic_ms())
		self:close_connection(connection, remaining)
	end
	self:prune_closing()
	local closing = self.closing
	self.closing = {}
	if #closing == 0 then
		return
	end
	for i = 1, #closing do
		local conn = closing[i]
		local remaining = deadline - bcn.monotonic_ms()
		if remaining <= 0 or not conn:wait_close(remaining) then
			bcn.log.warning("Forcing Antigravity cleanup at the node shutdown deadline")
			for j = 1, #closing do
				closing[j]:force_close()
			end
			for j = 1, #closing do
				closing[j]:wait_close(FORCE_CLOSE_WAIT_MS)
			end
			break
		end
	end
end

return runtime_mod
