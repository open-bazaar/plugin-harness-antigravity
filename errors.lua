-- Structured Antigravity ACP error types and HarnessFailure classification.
local errors = {}

local error_mt = {
	__tostring = function(e)
		return e.message or e.kind or "Antigravity error"
	end,
}

local function make(kind, message, code)
	return setmetatable({
		kind = kind,
		message = tostring(message or kind),
		code = code,
	}, error_mt)
end

function errors.rpc(message, code)
	return make("RpcError", message or "ACP RPC error", code)
end

function errors.disconnected(message)
	return make("Disconnected", message or "The Antigravity ACP process disconnected", nil)
end

function errors.not_sent(message)
	return make("NotSent", message or "The Antigravity ACP process is unavailable", nil)
end

function errors.protocol(message)
	return make("ProtocolError", message or "Invalid Antigravity ACP message", nil)
end

function errors.timeout(message)
	return make("TimeoutError", message or "Antigravity request timed out", nil)
end

function errors.os_error(message, code)
	return make("OSError", message or "Antigravity OS error", code)
end

function errors.is(err, kind)
	return type(err) == "table" and err.kind == kind
end

function errors.is_disconnected(err)
	return type(err) == "table" and (err.kind == "Disconnected" or err.kind == "NotSent")
end

function errors.io_code(err)
	if type(err) == "table" and type(err.code) == "string" and err.code ~= "" then
		return err.code
	end
	return nil
end

function errors.message(err)
	if type(err) == "table" and type(err.message) == "string" and err.message ~= "" then
		return err.message
	end
	local s = tostring(err)
	return s ~= "" and s or "Antigravity error"
end

function errors.failure(err)
	local reason = "protocol"
	local code = nil
	if type(err) == "table" then
		if err.kind == "TimeoutError" then
			reason = "timeout"
		elseif err.kind == "Disconnected" or err.kind == "NotSent" or err.kind == "OSError" then
			reason = "unavailable"
		elseif err.kind == "RpcError" then
			reason = "execution"
			code = err.code
		end
	end
	return {
		reason = reason,
		message = errors.message(err),
		needs_reconciliation = false,
		code = code,
	}
end

return errors
