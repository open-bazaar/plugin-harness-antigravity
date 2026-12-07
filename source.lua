-- Record the native Antigravity ACP stream through the BCN Audit service.
local bcn = require "bcn"
local values = require "values"

local source = {}

local EVENT_NAMES = {
	sent = "harness.source.sent",
	received = "harness.source.received",
}

local scratch_payload = { provider = "antigravity" }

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
	self.sequence = self.sequence + 1
	-- every packet would be one event; when nobody follows them, build none
	if not bcn.events.subscribed(EVENT_NAMES[direction]) then
		return
	end
	local timestamp = bcn.now()
	local observed = bcn.monotonic_ns()
	local payload = scratch_payload
	payload.source_id = self.id
	payload.sequence = self.sequence
	payload.direction = direction
	payload.data = data
	payload.occurred_at_ms = timestamp
	payload.monotonic_ns = observed
	bcn.events.publish(EVENT_NAMES[direction], self.context, payload, timestamp)
	payload.data = nil
end

function Source:stderr(data)
	if not bcn.events.subscribed("harness.source.stderr") then
		return
	end
	local payload = scratch_payload
	payload.source_id = self.id
	payload.sequence = nil
	payload.direction = nil
	payload.data = data
	payload.occurred_at_ms = nil
	payload.monotonic_ns = nil
	bcn.events.publish("harness.source.stderr", self.context, payload)
	payload.data = nil
end

function Source:close(returncode)
	if self.closed_emitted then
		return
	end
	self.closed_emitted = true
	bcn.events.publish("harness.source.closed", self.context, {
		provider = "antigravity",
		source_id = self.id,
		sequence = self.sequence,
		returncode = returncode,
	})
end

return source
