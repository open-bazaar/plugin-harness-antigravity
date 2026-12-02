-- Record the native Antigravity ACP stream through the BCN Audit service.
local bcn = require "bcn"
local values = require "values"

local source = {}

local EVENT_NAMES = {
	sent = "harness.source.sent",
	received = "harness.source.received",
}

local scratch_ctx = {}
local scratch_payload = { provider = "antigravity" }

local function fill_ctx(base)
	for k in pairs(scratch_ctx) do
		scratch_ctx[k] = nil
	end
	for k, v in pairs(base) do
		scratch_ctx[k] = v
	end
	return scratch_ctx
end

local Source = {}
Source.__index = Source

function source.new(context)
	return setmetatable({
		context = values.copy_shallow(context),
		id = bcn.uuid.v7(),
		sequence = 0,
		closed_emitted = false,
	}, Source)
end

function Source:set_provider_session_id(provider_session_id)
	self.context.provider_session_id = provider_session_id
end

function Source:set_turn_id(turn_id)
	self.context.turn_id = turn_id
end

function Source:packet(data, direction)
	local timestamp = bcn.now()
	local observed = bcn.monotonic_ns()
	self.sequence = self.sequence + 1
	local ctx = fill_ctx(self.context)
	local payload = scratch_payload
	payload.source_id = self.id
	payload.sequence = self.sequence
	payload.direction = direction
	payload.data = data
	payload.occurred_at_ms = timestamp
	payload.monotonic_ns = observed
	bcn.audit.publish(EVENT_NAMES[direction], ctx, payload, timestamp)
	payload.data = nil
end

function Source:stderr(data)
	local ctx = fill_ctx(self.context)
	local payload = scratch_payload
	payload.source_id = self.id
	payload.sequence = nil
	payload.direction = nil
	payload.data = data
	payload.occurred_at_ms = nil
	payload.monotonic_ns = nil
	bcn.audit.publish("harness.source.stderr", ctx, payload)
	payload.data = nil
end

function Source:close(returncode)
	if self.closed_emitted then
		return
	end
	self.closed_emitted = true
	bcn.audit.publish("harness.source.closed", self.context, {
		provider = "antigravity",
		source_id = self.id,
		sequence = self.sequence,
		returncode = returncode,
	})
end

return source
