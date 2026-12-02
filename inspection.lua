-- Read Antigravity CLI version, models, skills, and MCP servers without opening
-- a conversation.
local bcn = require "bcn"
local fs = require "bcn.fs"
local process = require "bcn.process"
local errors = require "errors"
local values = require "values"

local inspection = {}

local EFFORT_SUFFIXES = {
	low = true,
	medium = true,
	high = true,
	xhigh = true,
	max = true,
}

local SKILL_ROOTS = {
	{ dir = ".agents/skills", source = "workspace" },
	{ dir = ".agent/skills", source = "workspace" },
	{ dir = "_agents/skills", source = "workspace" },
	{ dir = "_agent/skills", source = "workspace" },
	{ dir = "~/.gemini/config/skills", source = "personal" },
	{ dir = "~/.gemini/skills", source = "personal" },
	{ dir = "~/.agents/skills", source = "personal" },
	{ dir = "~/.gemini/antigravity-cli/builtin/skills", source = "system" },
}

local MAX_SKILL_HEADER_BYTES = 16 * 1024

local function run_cli(workspace, args, timeout_ms)
	local ok, proc = pcall(process.spawn, {
		command = "agy",
		args = args,
		dir = workspace,
		env = values.EMPTY,
	})
	if not ok then
		error(errors.os_error(errors.message(proc), errors.io_code(proc)), 0)
	end
	pcall(proc.close_stdin, proc)
	local stdout_parts, stderr_parts = {}, {}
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
				local line = proc:read_error_line()
				if line == nil then
					break
				end
				stderr_parts[#stderr_parts + 1] = line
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
		error(errors.timeout("agy " .. tostring(args[1] or "") .. " timed out"), 0)
	end
	if exit_code ~= 0 then
		local stderr_text = values.strip(table.concat(stderr_parts))
		error(errors.os_error(stderr_text ~= "" and stderr_text or ("agy exited " .. tostring(exit_code))), 0)
	end
	return values.strip(table.concat(stdout_parts))
end

local function split_columns(line)
	local cols = {}
	local pos = 1
	local n = #line
	while #cols < 3 and pos <= n do
		local s, e = line:find("%s%s+", pos)
		if s == nil then
			break
		end
		cols[#cols + 1] = line:sub(pos, s - 1)
		pos = e + 1
	end
	if pos <= n then
		cols[#cols + 1] = line:sub(pos)
	end
	return cols
end

local function read_mcp_servers(listing)
	local configured = {}
	local order = {}
	for line in listing:gmatch("[^\r\n]+") do
		local trimmed = values.strip(line)
		local cols = split_columns(trimmed)
		if #cols == 4 and (cols[3] == "enabled" or cols[3] == "disabled") then
			if configured[cols[1]] == nil then
				order[#order + 1] = cols[1]
			end
			configured[cols[1]] = cols[3]
		end
	end

	local tools = {}
	for i = 1, #order do
		local name = order[i]
		if configured[name] == "enabled" then
			tools[name] = {}
		end
	end

	local cache = "~/.gemini/antigravity-cli/mcp"
	local ok_dirs, server_dirs = pcall(fs.list, cache)
	if ok_dirs and values.is_table(server_dirs) then
		for i = 1, #server_dirs do
			local srv = server_dirs[i]
			local list = tools[srv]
			if list ~= nil then
				local srv_dir = cache .. "/" .. srv
				local ok_files, files = pcall(fs.list, srv_dir)
				if ok_files and values.is_table(files) then
					for j = 1, #files do
						local fname = files[j]
						if values.is_string(fname) and values.ends_with(fname, ".json") then
							local ok_read, raw = pcall(fs.read, srv_dir .. "/" .. fname)
							if ok_read and values.is_string(raw) then
								local ok_dec, schema = pcall(bcn.json.decode, raw)
								if ok_dec and values.is_table(schema) and values.is_string(values.opt(schema.name)) then
									local desc = values.opt(schema.description)
									local params = values.opt(schema.parameters)
									list[#list + 1] = {
										name = schema.name,
										description = values.is_string(desc) and desc or nil,
										input_schema = (values.is_table(params) and not values.is_array(params))
											and values.strip_nulls(params) or nil,
									}
								end
							end
						end
					end
				end
			end
		end
	end

	local servers = {}
	for i = 1, #order do
		local name = order[i]
		local status = configured[name]
		servers[#servers + 1] = {
			name = name,
			connection = status == "disabled" and "disabled" or nil,
			tools = bcn.json.array(tools[name] or {}),
		}
	end
	return bcn.json.array(servers)
end

local function unquote_yaml(s)
	local trimmed = values.strip(s)
	if #trimmed >= 2 then
		local first = trimmed:byte(1)
		local last = trimmed:byte(#trimmed)
		if (first == 34 and last == 34) or (first == 39 and last == 39) then
			return trimmed:sub(2, #trimmed - 1)
		end
	end
	return trimmed
end

-- parse_skill_frontmatter reads name and description from a SKILL.md YAML header.
function inspection.parse_skill_frontmatter(content)
	if not values.is_string(content) then
		return nil, nil
	end
	local first_nl = content:find("\n", 1, true)
	if first_nl == nil then
		return nil, nil
	end
	if values.strip(content:sub(1, first_nl - 1)) ~= "---" then
		return nil, nil
	end
	local name, description = nil, nil
	local block_key = nil
	local block_fold = true
	local block_lines = nil
	local pos = first_nl + 1
	local n = #content

	local function finish_block()
		if block_key == "description" and block_lines ~= nil then
			description = values.strip(table.concat(block_lines, block_fold and " " or "\n"))
		elseif block_key == "name" and block_lines ~= nil then
			name = values.strip(table.concat(block_lines, " "))
		end
		block_key = nil
		block_lines = nil
	end

	while pos <= n do
		local nl = content:find("\n", pos, true)
		local line = nl ~= nil and content:sub(pos, nl - 1) or content:sub(pos)
		if line:byte(#line) == 13 then
			line = line:sub(1, #line - 1)
		end
		pos = nl ~= nil and (nl + 1) or (n + 1)
		local stripped = values.strip(line)
		if stripped == "---" then
			finish_block()
			break
		end
		if block_key ~= nil then
			local first = line:byte(1)
			if stripped == "" or first == 32 or first == 9 then
				if stripped ~= "" then
					block_lines[#block_lines + 1] = stripped
				end
				goto continue
			else
				finish_block()
			end
		end
		local k, rest = line:match("^([A-Za-z0-9_%-]+):(.*)$")
		if k ~= nil then
			local val = values.strip(rest)
			if val == ">" or val == ">-" or val == ">+" or val == "|" or val == "|-" or val == "|+" then
				block_key = k
				block_fold = (val:byte(1) == 62) -- '>'
				block_lines = {}
			elseif k == "name" then
				name = unquote_yaml(val)
			elseif k == "description" then
				description = unquote_yaml(val)
			end
		end
		::continue::
	end
	finish_block()
	if name == nil or name == "" then
		return nil, nil
	end
	return name, description or ""
end

local function discover_skills()
	local seen = {}
	local out = {}
	for i = 1, #SKILL_ROOTS do
		local spec = SKILL_ROOTS[i]
		local ok, entries = pcall(fs.list, spec.dir)
		if ok and values.is_table(entries) then
			for j = 1, #entries do
				local entry = entries[j]
				if values.is_string(entry) and entry ~= "" and entry:byte(1) ~= 46 then
					local skill_path = spec.dir .. "/" .. entry .. "/SKILL.md"
					local rok, raw = pcall(fs.read, skill_path, { max_bytes = MAX_SKILL_HEADER_BYTES })
					if rok and values.is_string(raw) then
						local name, desc = inspection.parse_skill_frontmatter(raw)
						if name ~= nil and not seen[name] then
							seen[name] = true
							out[#out + 1] = {
								name = name,
								description = desc or "",
								source = spec.source,
							}
						end
					end
				end
			end
		end
	end
	return bcn.json.array(out)
end

local function parse_models(listing)
	local models = {}
	local order = {}
	local efforts = {}
	for line in listing:gmatch("[^\r\n]+") do
		local id, name = line:match("^(%S+)%s+(.+)$")
		if id ~= nil and name ~= nil then
			name = values.strip(name)
			local base, suffix = id:match("^(.+)%-([^%-]+)$")
			if base ~= nil and EFFORT_SUFFIXES[suffix] then
				id = base
				local paren = name:find(" (", 1, true)
				if paren ~= nil then
					name = name:sub(1, paren - 1)
				end
				local list = efforts[id]
				if list == nil then
					list = {}
					efforts[id] = list
				end
				list[#list + 1] = suffix
			end
			if models[id] == nil then
				order[#order + 1] = id
			end
			models[id] = name
		end
	end
	local out = {}
	for i = 1, #order do
		local id = order[i]
		out[#out + 1] = {
			id = id,
			name = models[id],
			efforts = bcn.json.array(efforts[id] or {}),
		}
	end
	return bcn.json.array(out)
end

function inspection.inspect(workspace, timeout_ms)
	local budget = values.clamp_timeout_ms(timeout_ms, 60000)
	local deadline = bcn.monotonic_ms() + budget
	local function remaining()
		local rem = deadline - bcn.monotonic_ms()
		if rem <= 0 then
			error(errors.timeout("Antigravity inspection timed out"), 0)
		end
		return rem
	end

	local version = nil
	local ok, result = pcall(function()
		version = run_cli(workspace, { "--version" }, remaining())
		local listing = run_cli(workspace, { "models" }, remaining())
		local configured = run_cli(workspace, { "mcp", "list" }, remaining())
		return {
			available = true,
			version = version,
			models = parse_models(listing),
			skills = discover_skills(),
			mcp_servers = read_mcp_servers(configured),
			error = nil,
		}
	end)
	if ok then
		return result
	end
	return {
		available = version ~= nil,
		version = version,
		models = bcn.json.array({}),
		skills = bcn.json.array({}),
		mcp_servers = bcn.json.array({}),
		error = errors.message(result),
	}
end

return inspection
