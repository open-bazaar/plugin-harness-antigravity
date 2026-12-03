-- Read Antigravity account quota via non-interactive `agy -p /usage --output-format json`.
local bcn = require "bcn"
local process = require "bcn.process"
local values = require "values"

local quota = {}

local UNTOUCHED_RESET_TOLERANCE_MS <const> = 60000
local MS_PER_MINUTE <const> = 60000
local MINUTES_PER_DAY <const> = 24 * 60
local MINUTES_PER_WEEK <const> = 7 * MINUTES_PER_DAY
local DEFAULT_QUOTA_TIMEOUT_MS <const> = 60000
local QUOTA_ARGS = { "-p", "/usage", "--output-format", "json" }
local WINDOW_UNITS = {
	m = 1,
	h = 60,
	d = MINUTES_PER_DAY,
	w = MINUTES_PER_WEEK,
}

local function clean_label(v)
	if type(v) ~= "string" then
		return nil
	end
	local s = bcn.text.trim(v)
	return s ~= "" and s or nil
end

local function parse_window_minutes(v)
	local s = clean_label(v)
	if s == nil then
		return nil
	end
	local token = s:lower()
	if token == "weekly" then
		return MINUTES_PER_WEEK
	end
	if token == "daily" then
		return MINUTES_PER_DAY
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
	local dur = parse_window_minutes(bucket.window)
	if dur ~= nil then
		return dur
	end
	local bid = values.nonempty_string(bucket.id)
	if bid == nil then
		return nil
	end
	local last_part = bid:match("([^%-]+)$")
	return parse_window_minutes(last_part)
end

local function bucket_resets_at_ms(bucket, duration_minutes, observed_at_ms)
	local raw_ts = values.nonempty_string(bucket.reset_time)
	if raw_ts == nil then
		return nil
	end
	local ok, resets_at_ms = pcall(bcn.time.parse, raw_ts)
	if not ok or not values.is_int(resets_at_ms) then
		return nil
	end
	local frac = bucket.remaining_fraction
	local desc = clean_label(bucket.description)
	if values.is_number(frac)
		and frac >= 1.0
		and desc == nil
		and duration_minutes ~= nil
		and math.abs(resets_at_ms - observed_at_ms - duration_minutes * MS_PER_MINUTE) <= UNTOUCHED_RESET_TOLERANCE_MS then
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
	if type(raw) ~= "string" or bcn.text.is_blank(raw) then
		return nil
	end
	local ok, report = pcall(bcn.json.decode, raw)
	if not ok or type(report) ~= "table" then
		return nil
	end
	if report.status ~= "SUCCESS" then
		return nil
	end
	local cmd = report.command
	if type(cmd) ~= "table" then
		return nil
	end
	local cmd_name = cmd.name
	if cmd_name ~= "usage" and cmd_name ~= "quota" then
		return nil
	end
	local data = cmd.data
	if type(data) ~= "table" then
		return nil
	end
	local groups = data.groups
	if type(groups) ~= "table" or #groups == 0 then
		local top_buckets = data.buckets
		if type(top_buckets) == "table" and #top_buckets > 0 then
			groups = { { buckets = top_buckets } }
		else
			return nil
		end
	end

	local windows = {}
	for gi = 1, #groups do
		local group = groups[gi]
		if type(group) == "table" then
			local group_name = clean_label(group.name)
			local buckets = group.buckets
			if type(buckets) == "table" and #buckets > 0 then
				local group_windows = table.create(#buckets)
				for bi = 1, #buckets do
					local bucket = buckets[bi]
					if type(bucket) == "table" and bucket.disabled ~= true then
						local frac = bucket.remaining_fraction
						if values.is_number(frac) then
							local dur = bucket_duration_minutes(bucket)
							local clamped = math.max(0.0, math.min(1.0, frac)) * 100.0
							local label = group_name
								or clean_label(bucket.name)
								or clean_label(bucket.id)
							group_windows[#group_windows + 1] = {
								name = label,
								duration_minutes = dur,
								remaining_pct = clamped,
								resets_at_ms = bucket_resets_at_ms(bucket, dur, observed_at_ms),
							}
						end
					end
				end
				if #group_windows > 1 then
					table.sort(group_windows, by_duration)
				end
				for i = 1, #group_windows do
					windows[#windows + 1] = group_windows[i]
				end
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
	local budget = values.clamp_timeout_ms(timeout_ms, DEFAULT_QUOTA_TIMEOUT_MS)
	if budget <= 0 then
		return nil
	end
	local ok, res = pcall(process.run, {
		command = "agy",
		args = QUOTA_ARGS,
		dir = workspace,
		env = values.EMPTY,
		timeout_ms = budget,
	})
	if not ok or res.code ~= 0 then
		return nil
	end
	return quota.parse_report(res.stdout, bcn.now())
end

return quota
