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

local MAX_SKILL_HEADER_BYTES <const> = 16 * 1024
local DEFAULT_INSPECT_TIMEOUT_MS <const> = 60000
local MCP_CACHE_DIR <const> = "~/.gemini/antigravity-cli/mcp"
local UTF8_BOM <const> = "\239\187\191"
local SKILL_READ_OPTS = { max_bytes = MAX_SKILL_HEADER_BYTES }
local VERSION_ARGS = { "--version" }
local MODELS_ARGS = { "models" }
local MCP_LIST_ARGS = { "mcp", "list" }

local function run_cli(workspace, args, timeout_ms)
	local ok, res = pcall(process.run, {
		command = "agy",
		args = args,
		dir = workspace,
		env = values.EMPTY,
		timeout_ms = timeout_ms,
	})
	if not ok then
		if errors.io_code(res) == "timeout" then
			error(errors.timeout("agy " .. tostring(args[1] or "") .. " timed out"), 0)
		end
		error(errors.os_error(errors.message(res), errors.io_code(res)), 0)
	end
	if res.code ~= 0 then
		local stderr_text = bcn.text.trim(res.stderr or "")
		error(errors.os_error(stderr_text ~= "" and stderr_text or ("agy exited " .. tostring(res.code))), 0)
	end
	return bcn.text.trim(res.stdout or "")
end

local function split_columns(line)
	local cols = table.create(4)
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
		local trimmed = bcn.text.trim(line)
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

	local ok_dirs, server_dirs = pcall(fs.list, MCP_CACHE_DIR)
	if ok_dirs and type(server_dirs) == "table" then
		for i = 1, #server_dirs do
			local srv = server_dirs[i]
			local list = tools[srv]
			if list ~= nil then
				local srv_dir = MCP_CACHE_DIR .. "/" .. srv
				local ok_files, files = pcall(fs.list, srv_dir)
				if ok_files and type(files) == "table" then
					for j = 1, #files do
						local fname = files[j]
						if type(fname) == "string" and values.ends_with(fname, ".json") then
							local ok_read, raw = pcall(fs.read, srv_dir .. "/" .. fname)
							if ok_read and type(raw) == "string" then
								local ok_dec, schema = pcall(bcn.json.decode, raw)
								if ok_dec and type(schema) == "table" and type(schema.name) == "string" then
									local desc = schema.description
									local params = schema.parameters
									list[#list + 1] = {
										name = schema.name,
										description = type(desc) == "string" and desc or nil,
										input_schema = (type(params) == "table" and not bcn.json.is_array(params))
											and bcn.json.strip_nulls(params) or nil,
									}
								end
							end
						end
					end
				end
			end
		end
	end

	local servers = table.create(#order)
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

-- parse_skill_frontmatter extracts the YAML frontmatter block from a SKILL.md
-- document and decodes it with the host YAML parser.
function inspection.parse_skill_frontmatter(content)
	if type(content) ~= "string" then
		return nil, nil
	end
	if content:sub(1, 3) == UTF8_BOM then
		content = content:sub(4)
	end
	local first_nl = content:find("\n", 1, true)
	if first_nl == nil then
		return nil, nil
	end
	local open_end = first_nl - 1
	if open_end >= 1 and content:byte(open_end) == 13 then
		open_end = open_end - 1
	end
	if open_end < 3 or content:byte(1) ~= 45 or not content:sub(1, open_end):match("^%-%-%-[ \t]*$") then
		return nil, nil
	end
	local body_start = first_nl + 1
	local pos = body_start
	local n = #content
	local close_pos = nil
	while pos <= n do
		local nl = content:find("\n", pos, true)
		local line_end = nl ~= nil and (nl - 1) or n
		if line_end >= pos and content:byte(line_end) == 13 then
			line_end = line_end - 1
		end
		local b = content:byte(pos)
		if (b == 45 or b == 46) and line_end >= pos + 2 then
			local line = content:sub(pos, line_end)
			if line:match("^%-%-%-[ \t]*$") or line:match("^%.%.%.[ \t]*$") then
				close_pos = pos - 1
				break
			end
		end
		if nl == nil then
			break
		end
		pos = nl + 1
	end
	if close_pos == nil then
		return nil, nil
	end
	local ok, meta = pcall(bcn.yaml.decode, content:sub(body_start, close_pos))
	if not ok or type(meta) ~= "table" then
		return nil, nil
	end
	local name = type(meta.name) == "string" and bcn.text.trim(meta.name) or nil
	if name == nil or name == "" then
		return nil, nil
	end
	local desc = type(meta.description) == "string" and bcn.text.trim(meta.description) or ""
	return name, desc
end

local function discover_skills(workspace)
	local seen = {}
	local out = {}
	local ws_base = values.nonempty_string(workspace)
	for i = 1, #SKILL_ROOTS do
		local spec = SKILL_ROOTS[i]
		local dir = spec.dir
		if spec.source == "workspace" and ws_base ~= nil then
			dir = bcn.path.join(ws_base, spec.dir)
		end
		local ok, entries = pcall(fs.list, dir)
		if ok and type(entries) == "table" then
			for j = 1, #entries do
				local entry = entries[j]
				if type(entry) == "string" and entry ~= "" and entry:byte(1) ~= 46 then
					local skill_path = dir .. "/" .. entry .. "/SKILL.md"
					local rok, raw = pcall(fs.read, skill_path, SKILL_READ_OPTS)
					if rok and type(raw) == "string" then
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
			name = bcn.text.trim(name)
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
	local out = table.create(#order)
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

local function run_step(workspace, args, deadline)
	local rem <const> = deadline - bcn.monotonic_ms()
	if rem <= 0 then
		error(errors.timeout("Antigravity inspection timed out"), 0)
	end
	return run_cli(workspace, args, rem)
end

local function run_models(workspace, deadline)
	return parse_models(run_step(workspace, MODELS_ARGS, deadline))
end

local function run_mcp(workspace, deadline)
	return read_mcp_servers(run_step(workspace, MCP_LIST_ARGS, deadline))
end

function inspection.inspect(workspace, timeout_ms)
	local budget <const> = values.clamp_timeout_ms(timeout_ms, DEFAULT_INSPECT_TIMEOUT_MS)
	local deadline <const> = bcn.monotonic_ms() + budget

	local ok_ver, version = pcall(run_step, workspace, VERSION_ARGS, deadline)
	if not ok_ver then
		return {
			available = false,
			version = nil,
			models = bcn.json.array({}),
			skills = bcn.json.array({}),
			mcp_servers = bcn.json.array({}),
			error = errors.message(version),
		}
	end

	local skills <const> = discover_skills(workspace)

	local pending = 2
	local waiter = nil
	local models_ok, models_res
	local mcp_ok, mcp_res

	local function on_done()
		pending = pending - 1
		if pending == 0 and waiter ~= nil then
			local co <const> = waiter
			waiter = nil
			bcn.wakeup(co)
		end
	end

	bcn.fork(function()
		models_ok, models_res = pcall(run_models, workspace, deadline)
		on_done()
	end)
	bcn.fork(function()
		mcp_ok, mcp_res = pcall(run_mcp, workspace, deadline)
		on_done()
	end)
	while pending > 0 do
		waiter = coroutine.running()
		bcn.wait(waiter)
	end

	local err_msg = nil
	if not models_ok and not mcp_ok then
		err_msg = errors.message(models_res) .. "; " .. errors.message(mcp_res)
	elseif not models_ok then
		err_msg = errors.message(models_res)
	elseif not mcp_ok then
		err_msg = errors.message(mcp_res)
	end

	return {
		available = true,
		version = version,
		models = models_ok and models_res or bcn.json.array({}),
		skills = skills,
		mcp_servers = mcp_ok and mcp_res or bcn.json.array({}),
		error = err_msg,
	}
end

return inspection
