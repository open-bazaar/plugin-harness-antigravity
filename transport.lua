-- Carry Antigravity ACP JSON-RPC 2.0 requests, responses, and notifications over stdio.
local bcn = require "bcn"
local process = require "bcn.process"
local errors = require "errors"
local values = require "values"

local transport = {}

local EMPTY = values.EMPTY

local function validate_packet(raw)
	if not values.is_table(raw) or values.is_array(raw) then
		error(errors.protocol("ACP packet must be an object"), 0)
	end
	if values.opt(raw.jsonrpc) ~= "2.0" then
		error(errors.protocol("ACP packet requires jsonrpc=2.0"), 0)
	end
	local method = values.opt(raw.method)
	if method ~= nil and not values.is_string(method) then
		error(errors.protocol("ACP packet method must be a string"), 0)
	end
	local id = values.opt(raw.id)
	if id ~= nil and not values.is_int(id) and not values.is_string(id) then
		error(errors.protocol("ACP packet id must be an integer or string"), 0)
	end
	local params = values.opt(raw.params)
	if params == nil then
		params = EMPTY
	elseif not values.is_table(params) then
		error(errors.protocol("ACP packet params must be an object"), 0)
	end
	local err_obj = values.opt(raw.error)
	if err_obj ~= nil then
		if not values.is_table(err_obj)
			or not values.is_string(values.opt(err_obj.message))
			or not values.is_int(values.opt(err_obj.code)) then
			error(errors.protocol("ACP packet error must have integer code and string message"), 0)
		end
	end
	return {
		jsonrpc = "2.0",
		method = method,
		id = id,
		params = params,
		result = values.opt(raw.result),
		error = err_obj,
		raw = raw,
	}
end

function transport.packet_value(packet)
	if packet.error ~= nil then
		error(errors.rpc(packet.error.message, packet.error.code), 0)
	end
	return values.is_table(packet.result) and packet.result or EMPTY
end

local AcpProcess = {}
AcpProcess.__index = AcpProcess

function transport.start(opts)
	local ok, proc = pcall(process.spawn, {
		command = "agy",
		args = opts.args or EMPTY,
		dir = opts.cwd,
		env = opts.env or EMPTY,
		trim_newline = true,
	})
	if not ok then
		error(errors.os_error(errors.message(proc), errors.io_code(proc)), 0)
	end
	local self = setmetatable({
		proc = proc,
		source = opts.source,
		on_receive = opts.receive,
		on_answer = opts.answer,
		on_disconnected = opts.disconnected,
		timeout_ms = values.clamp_timeout_ms(opts.timeout_ms, 60000),
		failure = nil,
		sequence = 0,
		waiting = {}, -- int id -> waiter
		incoming = {}, -- id -> { cancelled = bool }
		write_queue = bcn.newqueue(),
		exit_code = nil,
		exited = false,
		exit_waiters = {},
		reader_done = false,
		errors_done = false,
		io_waiters = {},
		stdin_closed = false,
		closed = false,
		close_started = false,
		close_done = false,
		close_waiters = {},
	}, AcpProcess)

	bcn.fork(function()
		self:read_loop()
	end)
	bcn.fork(function()
		self:read_errors_loop()
	end)
	bcn.fork(function()
		self:watch_loop()
	end)
	return self
end

function AcpProcess:is_running()
	return self.failure == nil and not self.exited and not self.stdin_closed and not self.closed
end

function AcpProcess:has_incoming()
	return next(self.incoming) ~= nil
end

function AcpProcess:request_id()
	self.sequence = self.sequence + 1
	return self.sequence
end

function AcpProcess:wake_io_waiters()
	if self.reader_done and self.errors_done and #self.io_waiters > 0 then
		local waiters = self.io_waiters
		self.io_waiters = {}
		for i = 1, #waiters do
			bcn.wakeup(waiters[i])
		end
	end
end

function AcpProcess:send(message)
	if not self:is_running() then
		error(errors.not_sent("The Antigravity ACP process is unavailable"), 0)
	end
	local payload = values.copy_shallow(message)
	payload.jsonrpc = "2.0"
	local data = bcn.json.encode(payload)
	return self.write_queue(function()
		if not self:is_running() then
			error(errors.not_sent("The Antigravity ACP process is unavailable"), 0)
		end
		local ok = pcall(self.proc.write, self.proc, data .. "\n")
		if ok then
			if self.source ~= nil then
				self.source:packet(data, "sent")
			end
			return
		end
		error(errors.disconnected("The Antigravity ACP input pipe closed"), 0)
	end)
end

function AcpProcess:request(method, params, timeout_ms)
	local id = self:request_id()
	local waiter = {
		co = coroutine.running(),
		waiting = false,
		done = false,
		ok = false,
		packet = nil,
		err = nil,
	}
	self.waiting[id] = waiter
	local send_ok, send_err = pcall(self.send, self, {
		id = id,
		method = method,
		params = params or EMPTY,
	})
	if not send_ok then
		if self.waiting[id] == waiter then
			self.waiting[id] = nil
		end
		error(send_err, 0)
	end
	if not waiter.done then
		local budget = values.clamp_timeout_ms(timeout_ms, self.timeout_ms)
		waiter.waiting = true
		local handle = bcn.timeout(budget, function()
			if not waiter.done then
				waiter.done = true
				waiter.ok = false
				waiter.err = errors.timeout("Antigravity ACP request timed out: " .. tostring(method))
				if waiter.waiting then
					waiter.waiting = false
					bcn.wakeup(waiter.co)
				end
			end
		end)
		if waiter.waiting and not waiter.done then
			bcn.wait(waiter.co)
		end
		waiter.waiting = false
		handle.cancel()
	end
	if self.waiting[id] == waiter then
		self.waiting[id] = nil
	end
	if not waiter.ok then
		error(waiter.err, 0)
	end
	return transport.packet_value(waiter.packet)
end

function AcpProcess:respond(packet, state)
	local ok, result = pcall(self.on_answer, packet)
	if state.cancelled or self.closed then
		if self.incoming[packet.id] == state then
			self.incoming[packet.id] = nil
		end
		return
	end
	local reply
	if ok then
		reply = { id = packet.id, result = result }
	elseif errors.is(result, "RpcError") then
		reply = { id = packet.id, error = { code = result.code or -32603, message = errors.message(result) } }
	elseif errors.is(result, "ProtocolError") then
		reply = { id = packet.id, error = { code = -32602, message = errors.message(result) } }
	else
		bcn.log.error("Antigravity ACP client request %s failed: %s", tostring(packet.id), errors.message(result))
		reply = { id = packet.id, error = { code = -32603, message = errors.message(result) } }
	end
	if self:is_running() then
		pcall(self.send, self, reply)
	end
	if self.incoming[packet.id] == state then
		self.incoming[packet.id] = nil
	end
end

function AcpProcess:fail(err)
	if self.failure == nil then
		self.failure = err
	end
	local waiting = self.waiting
	self.waiting = {}
	for _, waiter in pairs(waiting) do
		if not waiter.done then
			waiter.done = true
			waiter.ok = false
			waiter.err = self.failure
			if waiter.waiting then
				waiter.waiting = false
				bcn.wakeup(waiter.co)
			end
		end
	end
	for _, state in pairs(self.incoming) do
		state.cancelled = true
	end
	self.incoming = {}
	if self.on_disconnected ~= nil then
		pcall(self.on_disconnected, self.failure)
	end
end

function AcpProcess:read_loop()
	local failure = errors.disconnected("The Antigravity ACP output pipe closed")
	local ok, err = pcall(function()
		while true do
			local line = self.proc:read_line()
			if line == nil then
				break
			end
			if self.source ~= nil then
				self.source:packet(line, "received")
			end
			local dec_ok, decoded = pcall(bcn.json.decode, line)
			if not dec_ok then
				error(errors.protocol("Invalid Antigravity ACP JSON: " .. tostring(decoded)), 0)
			end
			local packet = validate_packet(decoded)
			if packet.method ~= nil and packet.id ~= nil then
				if not self.closed then
					local state = { cancelled = false }
					self.incoming[packet.id] = state
					bcn.fork(function()
						self:respond(packet, state)
					end)
				end
			elseif packet.method == "$/cancel_request" then
				local req_id = values.opt(packet.params.requestId)
				if req_id ~= nil then
					local state = self.incoming[req_id]
					self.incoming[req_id] = nil
					if state ~= nil then
						state.cancelled = true
					end
				end
			elseif packet.method == nil and values.is_int(packet.id) and self.waiting[packet.id] ~= nil then
				local waiter = self.waiting[packet.id]
				self.waiting[packet.id] = nil
				if not waiter.done then
					waiter.done = true
					waiter.ok = true
					waiter.packet = packet
					if waiter.waiting then
						waiter.waiting = false
						bcn.wakeup(waiter.co)
					end
				end
			elseif self.on_receive ~= nil then
				self.on_receive(packet)
			end
		end
	end)
	if not ok then
		failure = errors.is(err, "ProtocolError") and err
			or errors.protocol("Invalid Antigravity ACP message: " .. errors.message(err))
		if not self.exited then
			pcall(self.proc.kill, self.proc)
		end
	end
	self.reader_done = true
	self:wake_io_waiters()
	self:fail(failure)
end

function AcpProcess:read_errors_loop()
	pcall(function()
		while true do
			local line = self.proc:read_error_line()
			if line == nil then
				break
			end
			bcn.log.debug("Antigravity ACP stderr: %s", line)
			if self.source ~= nil then
				self.source:stderr(line)
			end
		end
	end)
	self.errors_done = true
	self:wake_io_waiters()
end

function AcpProcess:watch_loop()
	local ok, code = pcall(self.proc.wait, self.proc)
	if not ok then
		code = -1
	end
	while not (self.reader_done and self.errors_done) do
		local co = coroutine.running()
		self.io_waiters[#self.io_waiters + 1] = co
		bcn.wait(co)
	end
	self.exit_code = code
	self.exited = true
	if #self.exit_waiters > 0 then
		local waiters = self.exit_waiters
		self.exit_waiters = {}
		for i = 1, #waiters do
			local w = waiters[i]
			if w.waiting then
				w.waiting = false
				bcn.wakeup(w.co)
			end
		end
	end
	if self.source ~= nil then
		pcall(self.source.close, self.source, code)
	end
	self:fail(errors.disconnected("Antigravity ACP process exited (" .. tostring(code) .. ")"))
end

function AcpProcess:wait_exit(timeout_ms)
	if self.exited then
		return true
	end
	local budget = values.clamp_timeout_ms(timeout_ms, 0)
	if budget <= 0 then
		return self.exited
	end
	local state = { co = coroutine.running(), waiting = true }
	self.exit_waiters[#self.exit_waiters + 1] = state
	local handle = bcn.timeout(budget, function()
		if state.waiting then
			state.waiting = false
			bcn.wakeup(state.co)
		end
	end)
	if state.waiting and not self.exited then
		bcn.wait(state.co)
	end
	state.waiting = false
	handle.cancel()
	return self.exited
end

function AcpProcess:close_stdin()
	if not self.stdin_closed then
		self.stdin_closed = true
		pcall(self.proc.close_stdin, self.proc)
	end
end

function AcpProcess:force_kill()
	self.closed = true
	self:close_stdin()
	if not self.exited then
		pcall(self.proc.kill, self.proc)
	end
end

function AcpProcess:close(timeout_ms)
	self.closed = true
	for _, state in pairs(self.incoming) do
		state.cancelled = true
	end
	self.incoming = {}
	if not self.close_started then
		self.close_started = true
		local budget = values.clamp_timeout_ms(timeout_ms, self.timeout_ms)
		bcn.fork(function()
			pcall(function()
				self:close_stdin()
				local started = bcn.monotonic_ms()
				local graceful = math.floor(budget * 0.5)
				if not self:wait_exit(graceful) then
					if not self.exited then
						pcall(self.proc.kill, self.proc)
					end
					local remaining = budget - (bcn.monotonic_ms() - started)
					if remaining > 0 then
						self:wait_exit(remaining)
					end
				end
				if not self.exited then
					pcall(self.proc.kill, self.proc)
					self:wait_exit(500)
				end
			end)
			self:fail(errors.disconnected("The Antigravity ACP process was closed"))
			if self.source ~= nil then
				pcall(self.source.close, self.source, self.exit_code)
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
		end)
	end
	return {
		done = function()
			return self.close_done
		end,
		force = function()
			self:force_kill()
		end,
		wait = function(wait_ms)
			if self.close_done then
				return true
			end
			local state = { co = coroutine.running(), waiting = true }
			self.close_waiters[#self.close_waiters + 1] = state
			local handle = nil
			if wait_ms ~= nil then
				local wait_budget = values.clamp_timeout_ms(wait_ms, 0)
				handle = bcn.timeout(wait_budget, function()
					if state.waiting then
						state.waiting = false
						bcn.wakeup(state.co)
					end
				end)
			end
			if state.waiting and not self.close_done then
				bcn.wait(state.co)
			end
			state.waiting = false
			if handle ~= nil then
				handle.cancel()
			end
			return self.close_done
		end,
	}
end

function AcpProcess:aclose(timeout_ms)
	local task = self:close(timeout_ms)
	task.wait(timeout_ms)
end

return transport
