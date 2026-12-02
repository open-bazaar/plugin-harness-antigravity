-- Read Antigravity account quota via non-interactive `agy -p /usage --output-format json`.
local bcn = require "bcn"
local process = require "bcn.process"
local values = require "values"

local quota = {}

local UNTOUCHED_RESET_TOLERANCE_MS = 60000
local WINDOW_UNITS = {
	m = 1,
	h = 60,
	d = 24 * 60,
	w = 7 * 24 * 60,
}

local function clean_label(v)
	if not values.is_string(v) then
		return nil
	end
	local s = values.strip(v)
	return s ~= "" and s or nil
end

local function parse_window_minutes(v)
	local s = clean_label(v)
	if s == nil then
		return nil
	end
	local token = s:lower()
	if token == "weekly" then
		return 7 * 24 * 60
	end
	if token == "daily" then
		return 24 * 60
	end
	local amount_s, unit = token:match("^(%d+)([mhdw])$")
	if amount_s ~= nil then
		local amount = tonumber(amount_s)
		if amount ~= nil and amount > 0 then
			return amount * WINDOW_UNITS[unit]
		end
	end
	return nil
end

local function bucket_duration_minutes(bucket)
	local dur = parse_window_minutes(values.opt(bucket.window))
	if dur ~= nil then
		return dur
	end
	local bid = values.nonempty_string(values.opt(bucket.id))
	if bid == nil then
		return nil
	end
	local last_part = bid:match("([^%-]+)$")
	return parse_window_minutes(last_part)
end

local function bucket_resets_at_ms(bucket, duration_minutes, observed_at_ms)
	local raw_ts = values.nonempty_string(values.opt(bucket.reset_time))
	if raw_ts == nil then
		return nil
	end
	local ok, resets_at_ms = pcall(bcn.time.parse, raw_ts)
	if not ok or not values.is_int(resets_at_ms) then
		return nil
	end
	local frac = values.opt(bucket.remaining_fraction)
	local desc = clean_label(values.opt(bucket.description))
	if values.is_number(frac)
		and frac >= 1.0
		and desc == nil
		and duration_minutes ~= nil
		and math.abs(resets_at_ms - observed_at_ms - duration_minutes * 60000) <= UNTOUCHED_RESET_TOLERANCE_MS then
		return nil
	end
	return resets_at_ms
end

local function by_duration(a, b)
	local da = a.duration_minutes
	local db = b.duration_minutes
	if (da == nil) ~= (db == nil) then
		return da ~= nil
	end
	if da == nil then
		return false
	end
	return da < db
end

function quota.parse_report(raw, observed_at_ms)
	if not values.is_string(raw) or values.strip(raw) == "" then
		return nil
	end
	local ok, report = pcall(bcn.json.decode, raw)
	if not ok or not values.is_table(report) then
		return nil
	end
	if values.opt(report.status) ~= "SUCCESS" then
		return nil
	end
	local cmd = values.opt(report.command)
	if not values.is_table(cmd) then
		return nil
	end
	local cmd_name = values.opt(cmd.name)
	if cmd_name ~= "usage" and cmd_name ~= "quota" then
		return nil
	end
	local data = values.opt(cmd.data)
	if not values.is_table(data) then
		return nil
	end
	local groups = values.opt(data.groups)
	if not values.is_table(groups) or #groups == 0 then
		local top_buckets = values.opt(data.buckets)
		if values.is_table(top_buckets) and #top_buckets > 0 then
			groups = { { buckets = top_buckets } }
		else
			return nil
		end
	end

	local windows = {}
	for gi = 1, #groups do
		local group = groups[gi]
		if values.is_table(group) then
			local group_name = clean_label(values.opt(group.name))
			local group_windows = {}
			local buckets = values.opt(group.buckets)
			if values.is_table(buckets) then
				for bi = 1, #buckets do
					local bucket = buckets[bi]
					if values.is_table(bucket) and values.opt(bucket.disabled) ~= true then
						local frac = values.opt(bucket.remaining_fraction)
						if values.is_number(frac) and not values.is_bool(frac) then
							local dur = bucket_duration_minutes(bucket)
							local clamped = math.max(0.0, math.min(1.0, frac)) * 100.0
							local label = group_name
								or clean_label(values.opt(bucket.name))
								or clean_label(values.opt(bucket.id))
							group_windows[#group_windows + 1] = {
								name = label,
								duration_minutes = dur,
								remaining_pct = clamped,
								resets_at_ms = bucket_resets_at_ms(bucket, dur, observed_at_ms),
							}
						end
					end
				end
			end
			table.sort(group_windows, by_duration)
			for i = 1, #group_windows do
				windows[#windows + 1] = group_windows[i]
			end
		end
	end
	if #windows == 0 then
		return nil
	end
	return {
		observed_at_ms = observed_at_ms,
		windows = bcn.json.array(windows),
	}
end

function quota.read_account_quota(workspace, timeout_ms)
	local ok, proc = pcall(process.spawn, {
		command = "agy",
		args = { "-p", "/usage", "--output-format", "json" },
		dir = workspace,
		env = values.EMPTY,
	})
	if not ok then
		return nil
	end
	pcall(proc.close_stdin, proc)
	local stdout_parts = {}
	local out_done, err_done, exit_done = false, false, false
	local exit_code = nil
	local co = coroutine.running()
	local waiting = false
	local function wake()
		if waiting and out_done and err_done and exit_done then
			waiting = false
			bcn.wakeup(co)
		end
	end
	bcn.fork(function()
		pcall(function()
			while true do
				local line = proc:read_line()
				if line == nil then
					break
				end
				stdout_parts[#stdout_parts + 1] = line
			end
		end)
		out_done = true
		wake()
	end)
	bcn.fork(function()
		pcall(function()
			while true do
				if proc:read_error_line() == nil then
					break
				end
			end
		end)
		err_done = true
		wake()
	end)
	bcn.fork(function()
		local wok, code = pcall(proc.wait, proc)
		exit_code = wok and code or -1
		exit_done = true
		wake()
	end)
	local timed_out = false
	local budget = values.clamp_timeout_ms(timeout_ms, 60000)
	local handle = bcn.timeout(budget, function()
		if waiting then
			timed_out = true
			waiting = false
			pcall(proc.kill, proc)
			bcn.wakeup(co)
		end
	end)
	if not (out_done and err_done and exit_done) then
		waiting = true
		bcn.wait(co)
		waiting = false
	end
	handle.cancel()
	if timed_out then
		pcall(proc.kill, proc)
		return nil
	end
	local observed_at_ms = bcn.now()
	if exit_code ~= 0 then
		return nil
	end
	return quota.parse_report(table.concat(stdout_parts), observed_at_ms)
end

return quota
