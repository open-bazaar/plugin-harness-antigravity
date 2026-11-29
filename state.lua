-- Inspection and read-only local state helpers for Antigravity CLI.

local json = require("bazaar.json")
local okFs, fsMod = pcall(require, "bazaar.fs")
local fs = (okFs and type(fsMod) == "table") and fsMod or nil

local DEFAULT_PROFILE_ROOT = "~/.gemini/antigravity-cli"
local MAX_JSON_FILE_BYTES = 1048576
local MAX_DETACHED_CHILDREN = 64
local MAX_MESSAGE_FILES = 2048
local TRANSCRIPT_MAX_TAIL_BYTES = 262144

local EFFORT_SUFFIXES = {
  low = true,
  medium = true,
  high = true,
  xhigh = true,
  max = true,
}

local HIGH_PRIORITY_MESSAGE = "MESSAGE_PRIORITY_HIGH"
local LOW_PRIORITY_MESSAGE = "MESSAGE_PRIORITY_LOW"
local KILLED_SUBAGENT_STATE = "SUBAGENT_STATE_KILLED"

local UTF8_REPLACEMENT = "\xEF\xBF\xBD"

local ARRAY_MT = (type(getmetatable) == "function" and json.array)
  and getmetatable(json.array({}))
  or nil
local JSON_NULL = json.null

local function isNull(v)
  return v == nil or (JSON_NULL ~= nil and v == JSON_NULL)
end

local function makeArray(tbl)
  if json.array then
    return json.array(tbl or {})
  end
  return tbl or {}
end

local function trim(s)
  if isNull(s) then
    return ""
  end
  return (tostring(s):gsub("^%s+", ""):gsub("%s+$", ""))
end

local function endsWith(str, suffix)
  if type(str) ~= "string" or type(suffix) ~= "string" then
    return false
  end
  local n = #suffix
  if n == 0 then
    return true
  end
  return #str >= n and str:sub(#str - n + 1) == suffix
end

local function isPlainObject(value)
  if type(value) ~= "table" then
    return false
  end
  if ARRAY_MT ~= nil and getmetatable(value) == ARRAY_MT then
    return false
  end
  local count = 0
  local allSeqInt = true
  local maxIdx = 0
  for k in pairs(value) do
    count = count + 1
    if allSeqInt then
      if type(k) == "number" and math.type(k) == "integer" and k >= 1 then
        if k > maxIdx then
          maxIdx = k
        end
      else
        allSeqInt = false
      end
    end
  end
  if count > 0 and allSeqInt and maxIdx == count then
    return false
  end
  return true
end

local function validSessionId(sessionId)
  if type(sessionId) ~= "string" then
    return nil
  end
  local n = #sessionId
  if n < 1 or n > 64 then
    return nil
  end
  if sessionId:find("^[A-Za-z0-9%-]+$") then
    return sessionId
  end
  return nil
end

local function decodeUtf8(raw, fatal)
  if type(raw) ~= "string" then
    return ""
  end
  if utf8 and type(utf8.len) == "function" then
    if utf8.len(raw) ~= nil then
      return raw
    end
    if fatal then
      error("Invalid UTF-8 byte sequence", 0)
    end
  end

  local out = {}
  local i = 1
  local len = #raw
  while i <= len do
    local b0 = string.byte(raw, i)
    if b0 < 0x80 then
      out[#out + 1] = string.char(b0)
      i = i + 1
    elseif (b0 & 0xE0) == 0xC0 then
      local b1 = string.byte(raw, i + 1)
      if not b1 or (b1 & 0xC0) ~= 0x80 then
        if fatal then
          error("Invalid UTF-8 byte sequence", 0)
        end
        out[#out + 1] = UTF8_REPLACEMENT
        i = i + 1
      else
        local cp = ((b0 & 0x1F) << 6) | (b1 & 0x3F)
        if cp < 0x80 then
          if fatal then
            error("Overlong UTF-8 byte sequence", 0)
          end
          out[#out + 1] = UTF8_REPLACEMENT
          i = i + 1
        else
          out[#out + 1] = raw:sub(i, i + 1)
          i = i + 2
        end
      end
    elseif (b0 & 0xF0) == 0xE0 then
      local b1, b2 = string.byte(raw, i + 1, i + 2)
      if not b1 or not b2 or (b1 & 0xC0) ~= 0x80 or (b2 & 0xC0) ~= 0x80 then
        if fatal then
          error("Invalid UTF-8 byte sequence", 0)
        end
        out[#out + 1] = UTF8_REPLACEMENT
        i = i + 1
      else
        local cp = ((b0 & 0x0F) << 12) | ((b1 & 0x3F) << 6) | (b2 & 0x3F)
        if cp < 0x800 or (cp >= 0xD800 and cp <= 0xDFFF) then
          if fatal then
            error("Invalid UTF-8 code point", 0)
          end
          out[#out + 1] = UTF8_REPLACEMENT
          i = i + 1
        else
          out[#out + 1] = raw:sub(i, i + 2)
          i = i + 3
        end
      end
    elseif (b0 & 0xF8) == 0xF0 then
      local b1, b2, b3 = string.byte(raw, i + 1, i + 3)
      if not b1 or not b2 or not b3
        or (b1 & 0xC0) ~= 0x80
        or (b2 & 0xC0) ~= 0x80
        or (b3 & 0xC0) ~= 0x80
      then
        if fatal then
          error("Invalid UTF-8 byte sequence", 0)
        end
        out[#out + 1] = UTF8_REPLACEMENT
        i = i + 1
      else
        local cp = ((b0 & 0x07) << 18) | ((b1 & 0x3F) << 12) | ((b2 & 0x3F) << 6) | (b3 & 0x3F)
        if cp < 0x10000 or cp > 0x10FFFF then
          if fatal then
            error("Invalid UTF-8 code point", 0)
          end
          out[#out + 1] = UTF8_REPLACEMENT
          i = i + 1
        else
          out[#out + 1] = raw:sub(i, i + 3)
          i = i + 4
        end
      end
    else
      if fatal then
        error("Invalid UTF-8 leading byte", 0)
      end
      out[#out + 1] = UTF8_REPLACEMENT
      i = i + 1
    end
  end
  return table.concat(out)
end

-- ---------- Inspection parsers ----------

local function parseModelsOutput(listing)
  local models = {}
  local modelOrder = {}
  local efforts = {}
  local effortSeen = {}

  local text = tostring(listing or "")
  for rawLine in (text .. "\n"):gmatch("(.-)\n") do
    local trimmed = trim(rawLine:gsub("\r$", ""))
    if trimmed ~= "" then
      local identifier, rawName = trimmed:match("^(%S+)%s+(.+)$")
      if identifier and rawName then
        local name = trim(rawName)
        local dash = identifier:match(".*()%-")
        if dash and dash > 1 then
          local base = identifier:sub(1, dash - 1)
          local effort = identifier:sub(dash + 1)
          if EFFORT_SUFFIXES[effort] then
            identifier = base
            local paren = name:find(" (", 1, true)
            if paren then
              name = name:sub(1, paren - 1)
            end
            local list = efforts[identifier]
            local seen = effortSeen[identifier]
            if not list then
              list = {}
              seen = {}
              efforts[identifier] = list
              effortSeen[identifier] = seen
            end
            if not seen[effort] then
              seen[effort] = true
              list[#list + 1] = effort
            end
          end
        end
        if models[identifier] == nil then
          modelOrder[#modelOrder + 1] = identifier
        end
        models[identifier] = name
      end
    end
  end

  local out = makeArray({})
  for _, id in ipairs(modelOrder) do
    out[#out + 1] = {
      id = id,
      name = models[id],
      efforts = makeArray(efforts[id] or {}),
      defaultEffort = "",
      default = false,
    }
  end
  return out
end

local function splitMcpColumns(line)
  local trimmed = trim(line)
  if trimmed == "" then
    return {}
  end
  local cols = {}
  local pos = 1
  while #cols < 3 do
    local s, e = trimmed:find("%s%s+", pos)
    if not s then
      break
    end
    cols[#cols + 1] = trimmed:sub(pos, s - 1)
    pos = e + 1
  end
  cols[#cols + 1] = trimmed:sub(pos)
  return cols
end

local function parseMcpListOutput(listing)
  local configured = {}
  local order = {}
  local text = tostring(listing or "")
  for rawLine in (text .. "\n"):gmatch("(.-)\n") do
    local cols = splitMcpColumns(rawLine:gsub("\r$", ""))
    if #cols == 4 and (cols[3] == "enabled" or cols[3] == "disabled") then
      if configured[cols[1]] == nil then
        order[#order + 1] = cols[1]
      end
      configured[cols[1]] = cols[3]
    end
  end
  return configured, order
end

local function safeLstat(path)
  if not fs then
    return nil
  end
  if type(fs.lstat) == "function" then
    local ok, st = pcall(fs.lstat, path)
    if ok then
      return st
    end
    return nil
  end
  if type(fs.stat) == "function" then
    local ok, st = pcall(fs.stat, path)
    if ok then
      return st
    end
    return nil
  end
  return nil
end

local function managedPath(root, parts, wantDir)
  local rootSt = safeLstat(root)
  if not rootSt or not rootSt.exists or rootSt.isSymlink or not rootSt.isDir then
    return nil
  end
  local current = root:gsub("/+$", "")
  local lastSt = rootSt
  for _, part in ipairs(parts) do
    if type(part) ~= "string"
      or part == ""
      or part == "."
      or part == ".."
      or part:find("/", 1, true)
      or part:find("\\", 1, true)
    then
      return nil
    end
    current = current .. "/" .. part
    local st = safeLstat(current)
    if not st or not st.exists or st.isSymlink then
      return nil
    end
    lastSt = st
  end
  if wantDir then
    return lastSt.isDir and current or nil
  end
  return (not lastSt.isDir) and current or nil
end

local function readJsonFile(path)
  if not fs then
    return nil
  end
  local st = safeLstat(path)
  if not st or not st.exists or st.isSymlink or st.isDir then
    return nil
  end
  if type(st.size) == "number" and st.size > MAX_JSON_FILE_BYTES then
    return nil
  end
  local ok, raw = pcall(fs.readFile, path)
  if not ok or type(raw) ~= "string" then
    return nil
  end
  local dok, parsed = pcall(json.decode, raw)
  if not dok then
    return nil
  end
  return parsed
end

local function readMcpServers(listing, profileRoot)
  if profileRoot == nil then
    profileRoot = DEFAULT_PROFILE_ROOT
  end
  local configured, order = parseMcpListOutput(listing)
  local toolsByServer = {}
  local enabledCount = 0
  for _, name in ipairs(order) do
    if configured[name] == "enabled" then
      toolsByServer[name] = {}
      enabledCount = enabledCount + 1
    end
  end

  if enabledCount > 0 and fs then
    local statFn = type(fs.lstat) == "function" and fs.lstat or (type(fs.stat) == "function" and fs.stat or nil)
    local rootSt = statFn and statFn(profileRoot) or nil
    if rootSt and rootSt.exists then
      if rootSt.isSymlink or not rootSt.isDir then
        error("Invalid Antigravity profile directory: " .. profileRoot, 0)
      end
      local cachePath = profileRoot:gsub("/+$", "") .. "/mcp"
      local cacheSt = statFn(cachePath)
      if cacheSt and cacheSt.exists then
        if cacheSt.isSymlink or not cacheSt.isDir then
          error("Invalid Antigravity MCP cache directory: " .. cachePath, 0)
        end
        -- 0.3 parity (inspection.py:55-63,96-101, F96): propagate read/JSON-parse/schema errors
        -- instead of swallowing corrupted cache files into a partial success list.
        local serverDirs = fs.readDir(cachePath) or {}
        table.sort(serverDirs, function(a, b)
          return tostring(a and a.name or "") < tostring(b and b.name or "")
        end)
        for _, dir in ipairs(serverDirs) do
          if type(dir) == "table" and dir.isDir and toolsByServer[dir.name] ~= nil then
            local serverPath = cachePath .. "/" .. dir.name
            local serverSt = statFn(serverPath)
            if not serverSt or not serverSt.exists or serverSt.isSymlink or not serverSt.isDir then
              error("Invalid Antigravity MCP server cache directory: " .. serverPath, 0)
            end
            local toolFiles = fs.readDir(serverPath) or {}
            table.sort(toolFiles, function(a, b)
              return tostring(a and a.name or "") < tostring(b and b.name or "")
            end)
            local bucket = toolsByServer[dir.name]
            for _, file in ipairs(toolFiles) do
              if type(file) == "table" and not file.isDir and endsWith(file.name, ".json") then
                local filePath = serverPath .. "/" .. file.name
                local raw = fs.readFile(filePath)
                if type(raw) ~= "string" then
                  error("Failed to read MCP tool cache file: " .. filePath, 0)
                end
                local dok, schema = pcall(json.decode, raw)
                if not dok then
                  error("Invalid MCP tool cache JSON in " .. filePath .. ": " .. tostring(schema), 0)
                end
                if not isPlainObject(schema) or type(schema.name) ~= "string" or schema.name == "" then
                  error("Invalid MCP tool schema in " .. filePath .. ": missing non-empty name", 0)
                end
                if not isNull(schema.description) and type(schema.description) ~= "string" then
                  error("Invalid MCP tool schema in " .. filePath .. ": description must be a string", 0)
                end
                if not isNull(schema.parameters) and not isPlainObject(schema.parameters) then
                  error("Invalid MCP tool schema in " .. filePath .. ": parameters must be a JSON object", 0)
                end
                local tool = {
                  name = schema.name,
                  description = type(schema.description) == "string" and schema.description or "",
                }
                if isPlainObject(schema.parameters) then
                  tool.parameters = schema.parameters
                end
                bucket[#bucket + 1] = tool
              end
            end
          end
        end
      end
    end
  end

  local servers = makeArray({})
  for _, name in ipairs(order) do
    local status = configured[name]
    local server = {
      name = name,
      status = status == "disabled" and "disabled" or "enabled",
      tools = makeArray(toolsByServer[name] or {}),
    }
    if status == "disabled" then
      server.connection = "disabled"
    end
    servers[#servers + 1] = server
  end
  return servers
end

-- ---------- Subagent & disk background-work detection ----------

local function inboxEntries(profileRoot, conversationId)
  if not fs then
    return nil
  end
  local inbox = managedPath(
    profileRoot,
    { "brain", conversationId, ".system_generated", "messages" },
    true
  )
  if not inbox then
    return nil
  end
  local ok, entries = pcall(fs.readDir, inbox)
  if not ok or type(entries) ~= "table" then
    return nil
  end
  local names = {}
  for _, ent in ipairs(entries) do
    local name = type(ent) == "table" and ent.name or nil
    if type(name) == "string" and endsWith(name, ".json") and name ~= "read.json" then
      names[#names + 1] = name
    end
  end
  if #names > MAX_MESSAGE_FILES then
    return nil
  end
  return { inbox = inbox, names = names }
end

local function readInboxMessages(profileRoot, conversationId)
  local listing = inboxEntries(profileRoot, conversationId)
  if not listing then
    return {}
  end
  local messages = {}
  for _, name in ipairs(listing.names) do
    local parsed = readJsonFile(listing.inbox .. "/" .. name)
    if isPlainObject(parsed) then
      messages[#messages + 1] = parsed
    end
  end
  return messages
end

local function detachedLaunchCallId(message, rootSessionId)
  if not isPlainObject(message) or message.sender ~= rootSessionId then
    return nil
  end
  local metadata = message.sourceMetadata
  if not isPlainObject(metadata) then
    return nil
  end
  local tool = metadata.tool
  if not isPlainObject(tool) then
    return nil
  end
  if not isNull(tool.conversationId) and tool.conversationId ~= rootSessionId then
    return nil
  end
  local call = tool.toolCall
  if not isPlainObject(call) or call.name ~= "invoke_subagent" then
    return nil
  end
  if type(call.id) == "string" and call.id ~= "" then
    return call.id
  end
  return nil
end

local function activeSubagentCalls(sessionId, toolCallIds, profileRoot)
  if profileRoot == nil then
    profileRoot = DEFAULT_PROFILE_ROOT
  end
  if not fs then
    return makeArray({})
  end
  local wanted = {}
  local wantedCount = 0
  if type(toolCallIds) == "table" then
    for k, v in pairs(toolCallIds) do
      if type(k) == "number" and type(v) == "string" and v ~= "" then
        if not wanted[v] then
          wanted[v] = true
          wantedCount = wantedCount + 1
        end
      elseif type(k) == "string" and k ~= "" and v == true then
        if not wanted[k] then
          wanted[k] = true
          wantedCount = wantedCount + 1
        end
      end
    end
  end
  if wantedCount == 0 then
    return makeArray({})
  end
  local validId = validSessionId(sessionId)
  if not validId then
    return makeArray({})
  end

  local subagentsDir = managedPath(
    profileRoot,
    { "brain", validId, ".system_generated", "subagents" },
    true
  )
  if not subagentsDir then
    return makeArray({})
  end

  local ok, entries = pcall(fs.readDir, subagentsDir)
  if not ok or type(entries) ~= "table" then
    return makeArray({})
  end

  local childIds = {}
  for _, ent in ipairs(entries) do
    local name = type(ent) == "table" and ent.name or nil
    if type(name) == "string" and endsWith(name, ".json") then
      local stem = name:sub(1, -6)
      if validSessionId(stem) then
        childIds[#childIds + 1] = stem
      end
    end
  end

  if #childIds == 0 or #childIds > MAX_DETACHED_CHILDREN then
    return makeArray({})
  end

  local reported = {}
  for _, msg in ipairs(readInboxMessages(profileRoot, validId)) do
    if type(msg.sender) == "string" then
      reported[msg.sender] = true
    end
  end

  local active = makeArray({})
  for _, childId in ipairs(childIds) do
    if not reported[childId] then
      local descriptor = readJsonFile(subagentsDir .. "/" .. childId .. ".json")
      if isPlainObject(descriptor)
        and (isNull(descriptor.conversationId) or descriptor.conversationId == childId)
        and descriptor.state ~= KILLED_SUBAGENT_STATE
      then
        for _, msg in ipairs(readInboxMessages(profileRoot, childId)) do
          local launchId = detachedLaunchCallId(msg, validId)
          if launchId and wanted[launchId] then
            active[#active + 1] = launchId
            break
          end
        end
      end
    end
  end
  return active
end

local function hasUnreadHighPriorityMessage(profileRoot, sessionId)
  local listing = inboxEntries(profileRoot, sessionId)
  if not listing or #listing.names == 0 then
    return false
  end
  local inbox = listing.inbox
  local names = listing.names
  local receipts = {}
  local readPath = inbox .. "/read.json"
  local readSt = safeLstat(readPath)
  if readSt and readSt.exists then
    local rawReceipts = readJsonFile(readPath)
    if not isPlainObject(rawReceipts) then
      return false
    end
    for k, v in pairs(rawReceipts) do
      if type(v) == "boolean" then
        receipts[k] = v
      end
    end
  end

  for _, name in ipairs(names) do
    local fileId = name:sub(1, -6)
    if receipts[fileId] ~= true then
      local parsed = readJsonFile(inbox .. "/" .. name)
      if isPlainObject(parsed) then
        if not (type(parsed.id) == "string" and receipts[parsed.id] == true) then
          if parsed.priority == HIGH_PRIORITY_MESSAGE then
            return true
          end
        end
      end
    end
  end
  return false
end

local function parseLastTranscriptLine(tailText, truncatedAtStart)
  local trimmed = tostring(tailText or ""):gsub("[\r\n]+$", "")
  if trimmed == "" then
    return nil
  end
  local nl = trimmed:match(".*()\n")
  if not nl and truncatedAtStart then
    return nil
  end
  local line = nl and trimmed:sub(nl + 1) or trimmed
  local ok, parsed = pcall(json.decode, line)
  if ok and isPlainObject(parsed) then
    return parsed
  end
  return nil
end

local function readLastTranscriptStep(profileRoot, sessionId)
  if not fs then
    return nil
  end
  local transcript = managedPath(
    profileRoot,
    { "brain", sessionId, ".system_generated", "logs", "transcript.jsonl" },
    false
  )
  if not transcript then
    return nil
  end
  local ok, step = pcall(function()
    local st = safeLstat(transcript)
    if not st or not st.exists or st.isSymlink or st.isDir or not (type(st.size) == "number" and st.size > 0) then
      return nil
    end
    local tailText
    local truncatedAtStart = false
    if type(fs.readFileTail) == "function" then
      tailText = fs.readFileTail(transcript, {
        maxBytes = TRANSCRIPT_MAX_TAIL_BYTES,
      })
      truncatedAtStart = st.size > TRANSCRIPT_MAX_TAIL_BYTES
    elseif st.size <= TRANSCRIPT_MAX_TAIL_BYTES then
      tailText = fs.readFile(transcript)
    else
      return nil
    end
    return parseLastTranscriptLine(tailText, truncatedAtStart)
  end)
  if not ok then
    return nil
  end
  return step
end

local function hasPendingReply(sessionId, profileRoot)
  if profileRoot == nil then
    profileRoot = DEFAULT_PROFILE_ROOT
  end
  if not fs then
    return false
  end
  local validId = validSessionId(sessionId)
  if not validId then
    return false
  end
  if hasUnreadHighPriorityMessage(profileRoot, validId) then
    return true
  end
  local lastStep = readLastTranscriptStep(profileRoot, validId)
  if not lastStep or lastStep.type ~= "SYSTEM_MESSAGE" then
    return false
  end
  local content = lastStep.content
  if type(content) ~= "string" then
    return true
  end
  return content:find("priority=" .. HIGH_PRIORITY_MESSAGE, 1, true) ~= nil
    or content:find("priority=" .. LOW_PRIORITY_MESSAGE, 1, true) == nil
end

local function hasLiveDiskBackgroundWork(sessionId, subagentCallIds, profileRoot)
  if profileRoot == nil then
    profileRoot = DEFAULT_PROFILE_ROOT
  end
  local ok, busy = pcall(function()
    local active = activeSubagentCalls(sessionId, subagentCallIds or {}, profileRoot)
    if #active > 0 then
      return true
    end
    if hasPendingReply(sessionId, profileRoot) then
      return true
    end
    return false
  end)
  if not ok then
    return false
  end
  return busy == true
end

local function resolveProfileRoot(env)
  if type(env) == "table" then
    local home = trim(env.HOME)
    if home == "" then
      home = trim(env.USERPROFILE)
    end
    if home ~= "" then
      return home:gsub("[\\/]+$", "") .. "/.gemini/antigravity-cli"
    end
  end
  return DEFAULT_PROFILE_ROOT
end

local function parseApiError(text)
  local status, message, code = text:match("Error (%d%d%d), Message: (.-), Status: ([A-Z_]+)")
  if status and message and code then
    return status, message, code
  end
  local stCode, httpCode, msg = text:match("([A-Z_]+) %(code (%d%d%d)%): ([^\0-\31\127]+)")
  if stCode and httpCode and msg then
    return httpCode, msg, stCode
  end
  return nil
end

local function extractResetHint(text)
  local ts = text:match("quotaResetTimeStamp:([^%s%]]+)")
  if ts and ts ~= "" then
    return "Resets at " .. ts .. "."
  end
  local delay = text:match("quotaResetDelay:([0-9%.a-zA-Zµμ]+)")
  if delay and delay ~= "" then
    return "Resets in " .. delay .. "."
  end
  local retry = text:match("retryDelay:([0-9%.a-zA-Zµμ]+)")
  if retry and retry ~= "" then
    return "Retry after " .. retry .. "."
  end
  return nil
end

-- Classify error text from trailing ACP error chunks or Antigravity error steps
-- (0.3 parity with bazaar_contrib_antigravity/state.py:classify_step_error).
local MAX_ERROR_PAYLOAD_BYTES = 16384
local ERROR_STEP_TYPE = 17

local function classifyErrorText(rawText, fromStepPayload)
  local text = tostring(rawText or "")
  if #text > MAX_ERROR_PAYLOAD_BYTES then
    text = text:sub(1, MAX_ERROR_PAYLOAD_BYTES)
  end
  if text:find("messages%.%d+%.content%.%d+%.thinking%.signature: Field required")
    or text:find("messages%.%d+%.content%.%d+: Invalid `signature` in `thinking` block")
    or text:find("INVALID_THINKING_SIGNATURE", 1, true)
  then
    return {
      message = "Antigravity's saved conversation has an invalid thinking signature and can no longer be sent to the model. The next turn will start a fresh Antigravity session.",
      code = "INVALID_THINKING_SIGNATURE",
      sessionBroken = true,
    }
  end

  local httpStatus, rawMessage, status = parseApiError(text)
  local quotaExhausted = text:find("reason:QUOTA_EXHAUSTED", 1, true) ~= nil
    or text:find("QUOTA_EXHAUSTED", 1, true) ~= nil

  if httpStatus then
    local message = trim(rawMessage)
    if message == "" then
      message = "Antigravity API error (" .. httpStatus .. ")."
    end
    if quotaExhausted and not message:lower():find("reset", 1, true) then
      local hint = extractResetHint(text)
      if hint then
        message = message:gsub("%.+$", "") .. " (" .. hint .. ")"
      end
    end
    local code = (status ~= "" and status) or (quotaExhausted and "QUOTA_EXHAUSTED" or httpStatus)
    return {
      message = message,
      code = code,
      sessionBroken = false,
    }
  end

  if quotaExhausted then
    local message = "You have reached your Antigravity quota for this period."
    local hint = extractResetHint(text)
    if hint then
      message = message .. " " .. hint
    end
    return {
      message = message,
      code = "QUOTA_EXHAUSTED",
      sessionBroken = false,
    }
  end

  if fromStepPayload then
    return {
      message = "Antigravity stopped this turn because of an error.",
      code = nil,
      sessionBroken = false,
    }
  end
  local cleaned = trim(text)
  return {
    message = cleaned ~= "" and cleaned or "Antigravity stopped this turn because of an error.",
    code = nil,
    sessionBroken = false,
  }
end

-- Read-only SQLite 3 table B-tree + WAL reader for conversations/<id>.db `steps` table
-- using bazaar.fs.readRange so arbitrarily large DB/WAL files (> 8 MiB) and arbitrary cell
-- offsets (> 4 MiB) are read on demand with bounded memory (0.3 I13 / F113 parity).
local function openStepsSqlite(dbPath)
  if not fs or type(fs.readRange) ~= "function" then
    return nil
  end
  local dbSt = safeLstat(dbPath)
  if not dbSt or not dbSt.exists or dbSt.isSymlink or dbSt.isDir or type(dbSt.size) ~= "number" or dbSt.size < 100 then
    return nil
  end
  local dbFileSize = dbSt.size
  local okHdr, rawHdr = pcall(fs.readRange, dbPath, 0, 100)
  if not okHdr or type(rawHdr) ~= "string" or #rawHdr < 100 or rawHdr:sub(1, 16) ~= "SQLite format 3\0" then
    return nil
  end

  local function u16be(s, p)
    local b1, b2 = string.byte(s, p, p + 1)
    if not b2 then return 0 end
    return (b1 << 8) | b2
  end
  local function u32be(s, p)
    local b1, b2, b3, b4 = string.byte(s, p, p + 3)
    if not b4 then return 0 end
    return (b1 << 24) | (b2 << 16) | (b3 << 8) | b4
  end
  local function readVarint(s, p)
    local v = 0
    local n = #s
    for i = 0, 8 do
      if p + i > n then
        return nil, p
      end
      local b = string.byte(s, p + i)
      if i == 8 then
        v = (v << 8) | b
        return v, p + 9
      end
      v = (v << 7) | (b & 0x7F)
      if (b & 0x80) == 0 then
        return v, p + i + 1
      end
    end
    return v, p + 9
  end
  local function readSignedInt(s, p, len)
    if len == 0 then return 0 end
    local v = string.byte(s, p) or 0
    if v >= 128 then v = v - 256 end
    for i = 1, len - 1 do
      v = (v << 8) | (string.byte(s, p + i) or 0)
    end
    return v
  end

  local pageSize = u16be(rawHdr, 17)
  if pageSize == 1 then pageSize = 65536 end
  if pageSize < 512 or (pageSize & (pageSize - 1)) ~= 0 then
    return nil
  end
  local reserved = string.byte(rawHdr, 21) or 0
  local usableSize = pageSize - reserved
  if usableSize < 480 then
    return nil
  end

  -- Index committed WAL frame byte offsets via chunked fs.readRange without loading the
  -- entire WAL into memory (removes the 8 MiB WAL file cap, F113).
  local walPageOffsets = {}
  local walFrameCount = 0
  local walPath = dbPath .. "-wal"
  local walSt = safeLstat(walPath)
  if walSt and walSt.exists then
    if walSt.isSymlink or walSt.isDir then
      return nil
    end
    if type(walSt.size) == "number" and walSt.size >= 32 then
      local walSize = walSt.size
      local okWalHdr, walHdr = pcall(fs.readRange, walPath, 0, 32)
      if not okWalHdr or type(walHdr) ~= "string" then
        local stillSt = safeLstat(walPath)
        if stillSt and stillSt.exists then
          return nil
        end
      elseif #walHdr == 32 then
        local magic = u32be(walHdr, 1)
        local walPageSize = u32be(walHdr, 9)
        if (magic == 0x377F0682 or magic == 0x377F0683) and walPageSize == pageSize then
          local salt1 = u32be(walHdr, 17)
          local salt2 = u32be(walHdr, 21)
          local frameLen = 24 + pageSize
          local framesPerChunk = math.max(1, (1024 * 1024) // frameLen)
          local pending = {}
          local fileOff = 32
          local stopScan = false
          while not stopScan and fileOff + frameLen <= walSize do
            local availFrames = (walSize - fileOff) // frameLen
            local readFrames = math.min(framesPerChunk, availFrames)
            local wantLen = readFrames * frameLen
            local okChunk, chunk = pcall(fs.readRange, walPath, fileOff, wantLen)
            if not okChunk or type(chunk) ~= "string" then
              return nil
            end
            if #chunk < frameLen then
              break
            end
            local pos = 1
            local chunkLen = #chunk
            while pos + frameLen - 1 <= chunkLen do
              local fPage = u32be(chunk, pos)
              local fDbSize = u32be(chunk, pos + 4)
              local fSalt1 = u32be(chunk, pos + 8)
              local fSalt2 = u32be(chunk, pos + 12)
              if fSalt1 ~= salt1 or fSalt2 ~= salt2 or fPage == 0 then
                stopScan = true
                break
              end
              walFrameCount = walFrameCount + 1
              local frameFileOff = fileOff + (pos - 1)
              pending[fPage] = frameFileOff + 24
              if fDbSize > 0 then
                for pg, pgOff in pairs(pending) do
                  walPageOffsets[pg] = pgOff
                end
                pending = {}
              end
              pos = pos + frameLen
            end
            if chunkLen < wantLen then
              break
            end
            fileOff = fileOff + wantLen
          end
        end
      end
    end
  end

  local pageCache = {}
  local pageCacheCount = 0
  local MAX_PAGE_CACHE = 128

  local function getPage(pgNo)
    if not pgNo or pgNo < 1 then
      return nil
    end
    local cached = pageCache[pgNo]
    if cached ~= nil then
      return cached
    end
    local buf
    local walOff = walPageOffsets[pgNo]
    if walOff ~= nil then
      local ok, raw = pcall(fs.readRange, walPath, walOff, pageSize)
      if ok and type(raw) == "string" and #raw == pageSize then
        buf = raw
      end
    else
      local off = (pgNo - 1) * pageSize
      if off + pageSize <= dbFileSize then
        local ok, raw = pcall(fs.readRange, dbPath, off, pageSize)
        if ok and type(raw) == "string" and #raw == pageSize then
          buf = raw
        end
      end
    end
    if not buf then
      return nil
    end
    if pageCacheCount >= MAX_PAGE_CACHE then
      pageCache = {}
      pageCacheCount = 0
    end
    pageCache[pgNo] = buf
    pageCacheCount = pageCacheCount + 1
    return buf
  end

  local maxOverflowHops = math.max(2048, (dbFileSize // pageSize) + walFrameCount + 64)

  -- Read exact 1-based byte slice [sliceStart, sliceStart + sliceLen - 1] from a cell payload,
  -- skipping preceding overflow pages without buffering them in memory (no 4 MiB cell-offset cap).
  local function readPayloadSlice(pageBuf, startPos, payloadSize, sliceStart, sliceLen)
    if not payloadSize or payloadSize <= 0 or not sliceStart or sliceStart < 1 or not sliceLen or sliceLen <= 0 then
      return ""
    end
    if sliceStart > payloadSize then
      return ""
    end
    local sliceEnd = math.min(payloadSize, sliceStart + sliceLen - 1)
    local maxLocal = usableSize - 35
    local minLocal = ((usableSize - 12) * 32) // 255 - 23
    local localSize = payloadSize
    if payloadSize > maxLocal then
      local k = minLocal + ((payloadSize - minLocal) % (usableSize - 4))
      localSize = (k <= maxLocal) and k or minLocal
    end
    local chunks = {}
    if sliceStart <= localSize then
      local takeEnd = math.min(localSize, sliceEnd)
      chunks[#chunks + 1] = pageBuf:sub(startPos + sliceStart - 1, startPos + takeEnd - 1)
    end
    if sliceEnd <= localSize or payloadSize <= maxLocal then
      return table.concat(chunks)
    end
    local ovPage = u32be(pageBuf, startPos + localSize)
    local ovChunkSize = usableSize - 4
    local curStart = localSize + 1
    local hops = 0
    while ovPage ~= 0 and curStart <= sliceEnd and hops < maxOverflowHops do
      hops = hops + 1
      local ovBuf = getPage(ovPage)
      if not ovBuf then
        break
      end
      local nextOv = u32be(ovBuf, 1)
      local curEnd = math.min(payloadSize, curStart + ovChunkSize - 1)
      if curEnd >= sliceStart then
        local takeStart = math.max(sliceStart, curStart)
        local takeEnd = math.min(sliceEnd, curEnd)
        local relStart = 5 + (takeStart - curStart)
        local relEnd = 5 + (takeEnd - curStart)
        chunks[#chunks + 1] = ovBuf:sub(relStart, relEnd)
      end
      curStart = curStart + ovChunkSize
      ovPage = nextOv
    end
    return table.concat(chunks)
  end

  local function readPayload(pageBuf, startPos, payloadSize, maxBytes)
    local want = payloadSize
    if maxBytes and want > maxBytes then
      want = maxBytes
    end
    return readPayloadSlice(pageBuf, startPos, payloadSize, 1, want)
  end

  local function decodeRecord(payload, rowid, maxColBytes)
    local hdrSize, pos = readVarint(payload, 1)
    if not hdrSize or hdrSize < 1 or hdrSize > #payload then
      return nil
    end
    local serialTypes = {}
    local hdrEnd = hdrSize
    while pos <= hdrEnd do
      local st, nextPos = readVarint(payload, pos)
      if not st or nextPos <= pos then
        break
      end
      serialTypes[#serialTypes + 1] = st
      pos = nextPos
    end
    local dataPos = hdrEnd + 1
    local cols = { _rowid = rowid }
    for i, st in ipairs(serialTypes) do
      if st == 0 then
        cols[i] = nil
      elseif st == 1 then
        cols[i] = readSignedInt(payload, dataPos, 1); dataPos = dataPos + 1
      elseif st == 2 then
        cols[i] = readSignedInt(payload, dataPos, 2); dataPos = dataPos + 2
      elseif st == 3 then
        cols[i] = readSignedInt(payload, dataPos, 3); dataPos = dataPos + 3
      elseif st == 4 then
        cols[i] = readSignedInt(payload, dataPos, 4); dataPos = dataPos + 4
      elseif st == 5 then
        cols[i] = readSignedInt(payload, dataPos, 6); dataPos = dataPos + 6
      elseif st == 6 then
        cols[i] = readSignedInt(payload, dataPos, 8); dataPos = dataPos + 8
      elseif st == 7 then
        cols[i] = nil; dataPos = dataPos + 8
      elseif st == 8 then
        cols[i] = 0
      elseif st == 9 then
        cols[i] = 1
      elseif st >= 12 then
        local byteLen = (st % 2 == 0) and ((st - 12) // 2) or ((st - 13) // 2)
        local take = byteLen
        if maxColBytes and take > maxColBytes then
          take = maxColBytes
        end
        if dataPos <= #payload then
          cols[i] = payload:sub(dataPos, math.min(#payload, dataPos + take - 1))
        else
          cols[i] = ""
        end
        dataPos = dataPos + byteLen
      end
    end
    return cols
  end

  local function walkTableBTreeCells(rootPage, visitor)
    local visited = {}
    local function visit(pgNo, depth)
      if depth > 64 or visited[pgNo] then
        return
      end
      visited[pgNo] = true
      local buf = getPage(pgNo)
      if not buf then
        return
      end
      local hdrOff = (pgNo == 1) and 101 or 1
      local ptype = string.byte(buf, hdrOff)
      local cellCount = u16be(buf, hdrOff + 3)
      if ptype == 0x05 then -- interior table b-tree
        local rightMost = u32be(buf, hdrOff + 8)
        local ptrStart = hdrOff + 12
        for i = 0, cellCount - 1 do
          local cOff = u16be(buf, ptrStart + i * 2) + 1
          local leftChild = u32be(buf, cOff)
          visit(leftChild, depth + 1)
        end
        visit(rightMost, depth + 1)
      elseif ptype == 0x0D then -- leaf table b-tree
        local ptrStart = hdrOff + 8
        for i = 0, cellCount - 1 do
          local cOff = u16be(buf, ptrStart + i * 2) + 1
          local payloadSize, p1 = readVarint(buf, cOff)
          local rowid, p2 = readVarint(buf, p1)
          if payloadSize and rowid then
            visitor(buf, p2, payloadSize, rowid)
          end
        end
      end
    end
    visit(rootPage, 0)
  end

  local function findRightmostCell(rootPage)
    local visited = {}
    local function visit(pgNo, depth)
      if depth > 64 or visited[pgNo] then
        return nil
      end
      visited[pgNo] = true
      local buf = getPage(pgNo)
      if not buf then
        return nil
      end
      local hdrOff = (pgNo == 1) and 101 or 1
      local ptype = string.byte(buf, hdrOff)
      local cellCount = u16be(buf, hdrOff + 3)
      if ptype == 0x05 then -- interior table b-tree: descend right-to-left
        local rightMost = u32be(buf, hdrOff + 8)
        local rBuf, rP2, rSize, rRowid = visit(rightMost, depth + 1)
        if rBuf then
          return rBuf, rP2, rSize, rRowid
        end
        local ptrStart = hdrOff + 12
        for i = cellCount - 1, 0, -1 do
          local cOff = u16be(buf, ptrStart + i * 2) + 1
          local leftChild = u32be(buf, cOff)
          local lBuf, lP2, lSize, lRowid = visit(leftChild, depth + 1)
          if lBuf then
            return lBuf, lP2, lSize, lRowid
          end
        end
      elseif ptype == 0x0D then -- leaf table b-tree: highest rowid is last cell
        local ptrStart = hdrOff + 8
        for i = cellCount - 1, 0, -1 do
          local cOff = u16be(buf, ptrStart + i * 2) + 1
          local payloadSize, p1 = readVarint(buf, cOff)
          local rowid, p2 = readVarint(buf, p1)
          if payloadSize and rowid then
            return buf, p2, payloadSize, rowid
          end
        end
      end
      return nil
    end
    return visit(rootPage, 0)
  end

  local function walkTableBTree(rootPage, visitor, maxPayloadBytes)
    walkTableBTreeCells(rootPage, function(buf, p2, payloadSize, rowid)
      local payload = readPayload(buf, p2, payloadSize, maxPayloadBytes)
      local cols = decodeRecord(payload, rowid, maxPayloadBytes)
      if cols then
        visitor(cols, buf, p2, payloadSize, rowid)
      end
    end)
  end

  local function serialTypeLen(st)
    if st == 0 or st == 8 or st == 9 then return 0
    elseif st == 1 then return 1
    elseif st == 2 then return 2
    elseif st == 3 then return 3
    elseif st == 4 then return 4
    elseif st == 5 then return 6
    elseif st == 6 or st == 7 then return 8
    elseif st >= 12 then
      return (st % 2 == 0) and ((st - 12) // 2) or ((st - 13) // 2)
    end
    return 0
  end

  local function readRecordHeader(buf, p2, payloadSize)
    local probe = readPayloadSlice(buf, p2, payloadSize, 1, 512)
    local hdrSize, pos = readVarint(probe, 1)
    if not hdrSize or hdrSize < 1 then
      return nil, nil, nil
    end
    if hdrSize > #probe then
      if hdrSize > payloadSize or hdrSize > 1024 * 1024 then
        return nil, nil, nil
      end
      probe = readPayloadSlice(buf, p2, payloadSize, 1, hdrSize)
      if #probe < hdrSize then
        return nil, nil, nil
      end
    end
    return probe, hdrSize, pos
  end

  local function readColumnInt(buf, p2, payloadSize, targetCol, rowid, isRowidAlias)
    if isRowidAlias then
      return rowid
    end
    local probe, hdrSize, pos = readRecordHeader(buf, p2, payloadSize)
    if not probe then
      return nil
    end
    local offset = hdrSize + 1
    local targetSt = nil
    local colIdx = 0
    while pos <= hdrSize and colIdx < targetCol do
      local st, nextPos = readVarint(probe, pos)
      if not st or nextPos <= pos then
        break
      end
      colIdx = colIdx + 1
      if colIdx == targetCol then
        targetSt = st
        break
      end
      offset = offset + serialTypeLen(st)
      pos = nextPos
    end
    if targetSt == nil or targetSt == 0 then
      return nil
    elseif targetSt == 8 then
      return 0
    elseif targetSt == 9 then
      return 1
    elseif targetSt >= 1 and targetSt <= 6 then
      local byteLen = serialTypeLen(targetSt)
      local wantEnd = offset + byteLen - 1
      if wantEnd <= #probe then
        return readSignedInt(probe, offset, byteLen)
      end
      local data = readPayloadSlice(buf, p2, payloadSize, offset, byteLen)
      if #data < byteLen then
        return nil
      end
      return readSignedInt(data, 1, byteLen)
    end
    return nil
  end

  local function readColumnBytes(buf, p2, payloadSize, targetCol, maxColBytes)
    -- Read record header to locate targetCol's exact byte offset and slice directly up to maxColBytes.
    local probe, hdrSize, pos = readRecordHeader(buf, p2, payloadSize)
    if not probe then
      return ""
    end
    local offset = hdrSize + 1
    local targetSt = nil
    local colIdx = 0
    while pos <= hdrSize and colIdx < targetCol do
      local st, nextPos = readVarint(probe, pos)
      if not st or nextPos <= pos then
        break
      end
      colIdx = colIdx + 1
      if colIdx == targetCol then
        targetSt = st
        break
      end
      offset = offset + serialTypeLen(st)
      pos = nextPos
    end
    if not targetSt or targetSt < 12 then
      return ""
    end
    local byteLen = serialTypeLen(targetSt)
    local take = math.min(byteLen, maxColBytes)
    if take <= 0 then
      return ""
    end
    local wantEnd = offset + take - 1
    if wantEnd <= #probe then
      return probe:sub(offset, wantEnd)
    end
    return readPayloadSlice(buf, p2, payloadSize, offset, take)
  end

  -- Locate `steps` table rootpage & schema from sqlite_master (page 1).
  local stepsRoot, stepsSql = nil, nil
  walkTableBTree(1, function(cols)
    if cols[1] == "table" and cols[2] == "steps" and type(cols[4]) == "number" then
      stepsRoot = cols[4]
      stepsSql = type(cols[5]) == "string" and cols[5] or ""
    end
  end, 4096)
  if not stepsRoot then
    return nil
  end

  local function stripIdent(raw)
    local s = trim(raw or "")
    local inner = s:match('^"([^"]+)"')
      or s:match("^`([^`]+)`")
      or s:match("^%[([^%]]+)%]")
      or s:match("^([A-Za-z_][A-Za-z0-9_]*)")
    return inner and inner:lower() or nil
  end

  -- Parse column positions and whether `idx` is an INTEGER PRIMARY KEY alias for rowid
  -- (both inline e.g. `idx INTEGER NOT NULL PRIMARY KEY` and table-level `PRIMARY KEY (idx)`).
  local isWithoutRowid = stepsSql:upper():find("%)%s*WITHOUT%s+ROWID") ~= nil
  local idxCol, idxIsInteger, idxHasInlinePk, typeCol, payloadCol = nil, false, false, nil, nil
  local tablePkCol = nil
  local body = stepsSql:match("%((.*)%)")
  if body then
    local colIndex = 0
    local depth = 0
    local startPos = 1
    local function restAfterIdent(raw)
      local s = trim(raw or "")
      local r = s:match('^"[^"]+"%s*(.*)$')
        or s:match("^`[^`]+`%s*(.*)$")
        or s:match("^%[[^%]]+%]%s*(.*)$")
        or s:match("^[A-Za-z_][A-Za-z0-9_]*%s*(.*)$")
      return r or ""
    end
    local function isExactIntegerColumnType(restUpper)
      -- SQLite rowid alias requires exact declared type INTEGER (not INT/BIGINT/etc.)
      -- followed immediately by end-of-def or a column constraint keyword.
      local after = restUpper:match("^INTEGER(.*)$")
      if not after then
        return false
      end
      local nextWord = after:match("^%s+([A-Z_]+)")
      if not nextWord then
        return after:match("^%s*$") ~= nil
      end
      return nextWord == "PRIMARY"
        or nextWord == "NOT"
        or nextWord == "NULL"
        or nextWord == "UNIQUE"
        or nextWord == "CHECK"
        or nextWord == "DEFAULT"
        or nextWord == "COLLATE"
        or nextWord == "REFERENCES"
        or nextWord == "GENERATED"
        or nextWord == "AS"
        or nextWord == "CONSTRAINT"
    end
    local function hasRowidInlinePrimaryKey(restUpper)
      -- Match column-level PRIMARY KEY not followed by DESC (SQLite rowid-alias rule).
      for afterPk in restUpper:gmatch("PRIMARY%s+KEY(.*)") do
        if not afterPk:match("^%s+DESC%f[^A-Z0-9_]") then
          return true
        end
      end
      return false
    end
    local function handleDef(def)
      local cleaned = trim(def)
      if cleaned == "" then return end
      local upper = cleaned:upper()
      local pkInside = upper:match("^PRIMARY%s+KEY%s*%(([^)]+)%)")
        or upper:match("^CONSTRAINT%s+%S+%s+PRIMARY%s+KEY%s*%(([^)]+)%)")
      if pkInside then
        if not pkInside:find(",", 1, true) then
          local origInside = cleaned:match("[Pp][Rr][Ii][Mm][Aa][Rr][Yy]%s+[Kk][Ee][Yy]%s*%(([^)]+)%)")
          tablePkCol = stripIdent(origInside)
        end
        return
      end
      if upper:find("^PRIMARY%s+KEY") or upper:find("^UNIQUE") or upper:find("^CHECK")
        or upper:find("^FOREIGN%s+KEY") or upper:find("^CONSTRAINT")
      then
        return
      end
      colIndex = colIndex + 1
      local low = stripIdent(cleaned)
      if low then
        if low == "idx" then
          idxCol = colIndex
          local restUpper = restAfterIdent(cleaned):upper()
          if isExactIntegerColumnType(restUpper) then
            idxIsInteger = true
          end
          if hasRowidInlinePrimaryKey(restUpper) then
            idxHasInlinePk = true
          end
        elseif low == "step_type" then
          typeCol = colIndex
        elseif low == "step_payload" then
          payloadCol = colIndex
        end
      end
    end
    for i = 1, #body do
      local ch = string.byte(body, i)
      if ch == 40 then depth = depth + 1
      elseif ch == 41 then depth = math.max(0, depth - 1)
      elseif ch == 44 and depth == 0 then
        handleDef(body:sub(startPos, i - 1))
        startPos = i + 1
      end
    end
    handleDef(body:sub(startPos))
  end
  local idxIsRowid = (not isWithoutRowid) and idxIsInteger and (idxHasInlinePk or tablePkCol == "idx")
  if not idxCol or not typeCol or not payloadCol then
    return nil
  end

  return {
    walkSteps = function(visitor)
      walkTableBTreeCells(stepsRoot, function(buf, p2, payloadSize, rowid)
        local rowIdx = readColumnInt(buf, p2, payloadSize, idxCol, rowid, idxIsRowid)
        if type(rowIdx) == "number" then
          visitor(rowIdx, buf, p2, payloadSize)
        end
      end)
    end,
    findLatestStep = function()
      if idxIsRowid then
        local buf, p2, payloadSize, rowid = findRightmostCell(stepsRoot)
        if buf and type(rowid) == "number" then
          return rowid, buf, p2, payloadSize
        end
        return nil
      end
      local bestIdx = nil
      local bestBuf, bestP2, bestSize = nil, nil, nil
      walkTableBTreeCells(stepsRoot, function(buf, p2, payloadSize, rowid)
        local rowIdx = readColumnInt(buf, p2, payloadSize, idxCol, rowid, false)
        if type(rowIdx) == "number" and (bestIdx == nil or rowIdx > bestIdx) then
          bestIdx = rowIdx
          bestBuf = buf
          bestP2 = p2
          bestSize = payloadSize
        end
      end)
      return bestIdx, bestBuf, bestP2, bestSize
    end,
    readStepType = function(buf, p2, payloadSize)
      return readColumnInt(buf, p2, payloadSize, typeCol, nil, false)
    end,
    readStepPayload = function(buf, p2, payloadSize, maxBytes)
      return readColumnBytes(buf, p2, payloadSize, payloadCol, maxBytes)
    end,
  }
end

local function readLastStepIndex(sessionId, profileRoot)
  if profileRoot == nil then
    profileRoot = DEFAULT_PROFILE_ROOT
  end
  local validId = validSessionId(sessionId)
  if not validId then
    return nil
  end
  local rootSt = safeLstat(profileRoot)
  if rootSt and (rootSt.isSymlink or (rootSt.exists and not rootSt.isDir)) then
    return nil
  end
  local convPath = profileRoot:gsub("/+$", "") .. "/conversations"
  local convSt = safeLstat(convPath)
  if not convSt or not convSt.exists then
    return -1
  end
  if convSt.isSymlink or not convSt.isDir then
    return nil
  end
  local dbPath = convPath .. "/" .. validId .. ".db"
  local st = safeLstat(dbPath)
  if not st or not st.exists then
    return -1
  end
  if st.isSymlink or st.isDir then
    return nil
  end
  local ok, maxIdx = pcall(function()
    local db = openStepsSqlite(dbPath)
    if not db then
      return nil
    end
    local latestIdx = db.findLatestStep()
    if type(latestIdx) ~= "number" then
      return -1
    end
    return latestIdx
  end)
  if not ok then
    return nil
  end
  return maxIdx
end

local function readStepError(sessionId, afterIndex, profileRoot)
  if afterIndex == nil then
    return nil, false
  end
  if profileRoot == nil then
    profileRoot = DEFAULT_PROFILE_ROOT
  end
  local validId = validSessionId(sessionId)
  if not validId then
    return nil, false
  end
  local dbPath = managedPath(profileRoot, { "conversations", validId .. ".db" }, false)
  if not dbPath then
    return nil, false
  end
  local ok, outcome, checked = pcall(function()
    local db = openStepsSqlite(dbPath)
    if not db then
      return nil, false
    end
    local latestIdx, bestBuf, bestP2, bestSize = db.findLatestStep()
    if not bestBuf or type(latestIdx) ~= "number" or latestIdx <= afterIndex then
      return nil, true
    end
    local bestType = db.readStepType(bestBuf, bestP2, bestSize)
    if bestType ~= ERROR_STEP_TYPE then
      return nil, true
    end
    local rawPayload = db.readStepPayload(bestBuf, bestP2, bestSize, MAX_ERROR_PAYLOAD_BYTES)
    local text = ""
    if type(rawPayload) == "string" and rawPayload ~= "" then
      text = decodeUtf8(rawPayload:sub(1, MAX_ERROR_PAYLOAD_BYTES), false)
    end
    return classifyErrorText(text, true), true
  end)
  if not ok then
    return nil, false
  end
  return outcome, checked == true
end

local function extractTranscriptStepIndex(step)
  if not isPlainObject(step) then
    return nil
  end
  if type(step.step_index) == "number" and math.type(step.step_index) == "integer" then
    return step.step_index
  end
  if type(step.stepIndex) == "number" and math.type(step.stepIndex) == "integer" then
    return step.stepIndex
  end
  return nil
end

local function readTranscriptWatermark(sessionId, profileRoot)
  if profileRoot == nil then
    profileRoot = DEFAULT_PROFILE_ROOT
  end
  if not fs then
    return nil
  end
  local validId = validSessionId(sessionId)
  if not validId then
    return nil
  end
  local rootSt = safeLstat(profileRoot)
  if rootSt and (rootSt.isSymlink or (rootSt.exists and not rootSt.isDir)) then
    return nil
  end
  local current = profileRoot:gsub("/+$", "")
  local parts = { "brain", validId, ".system_generated", "logs", "transcript.jsonl" }
  for idx, part in ipairs(parts) do
    current = current .. "/" .. part
    local st = safeLstat(current)
    if not st or not st.exists then
      return { size = 0, stepIndex = -1 }
    end
    if st.isSymlink then
      return nil
    end
    local wantDir = idx < #parts
    if wantDir and not st.isDir then
      return nil
    end
    if not wantDir then
      if st.isDir or type(st.size) ~= "number" then
        return nil
      end
      local lastStep = readLastTranscriptStep(profileRoot, validId)
      return {
        size = st.size,
        stepIndex = extractTranscriptStepIndex(lastStep),
      }
    end
  end
  return nil
end

local function readLastTranscriptError(sessionId, watermark, profileRoot)
  -- 0.3 parity (F112): require per-turn watermark and only inspect entries strictly after it.
  if type(watermark) ~= "table" or type(watermark.size) ~= "number" then
    return nil
  end
  if profileRoot == nil then
    profileRoot = DEFAULT_PROFILE_ROOT
  end
  if not fs then
    return nil
  end
  local validId = validSessionId(sessionId)
  if not validId then
    return nil
  end
  local transcript = managedPath(
    profileRoot,
    { "brain", validId, ".system_generated", "logs", "transcript.jsonl" },
    false
  )
  if not transcript then
    return nil
  end
  local st = safeLstat(transcript)
  if not st or not st.exists or st.isSymlink or st.isDir or type(st.size) ~= "number" then
    return nil
  end
  if st.size <= watermark.size then
    return nil
  end
  local ok, step = pcall(function()
    local startOff = math.max(watermark.size, st.size - TRANSCRIPT_MAX_TAIL_BYTES)
    local readLen = st.size - startOff
    if readLen <= 0 then
      return nil
    end
    local tailText
    if type(fs.readRange) == "function" then
      tailText = fs.readRange(transcript, startOff, readLen)
    elseif type(fs.readFileTail) == "function" then
      tailText = fs.readFileTail(transcript, { maxBytes = readLen })
    elseif st.size <= TRANSCRIPT_MAX_TAIL_BYTES then
      local all = fs.readFile(transcript)
      tailText = type(all) == "string" and all:sub(startOff + 1) or ""
    else
      return nil
    end
    local truncatedAtStart = startOff > watermark.size
    return parseLastTranscriptLine(tailText, truncatedAtStart)
  end)
  if not ok or not isPlainObject(step) then
    return nil
  end
  local entryIdx = extractTranscriptStepIndex(step)
  if watermark.stepIndex ~= nil and entryIdx ~= nil and entryIdx <= watermark.stepIndex then
    return nil
  end
  local stype = tostring(step.type or "")
  if stype == "ERROR" or stype == "ERROR_MESSAGE" or stype == "CORTEX_STEP_TYPE_ERROR_MESSAGE" then
    local content = type(step.content) == "string" and step.content
      or (type(step.error) == "string" and step.error)
      or (type(step.message) == "string" and step.message)
      or ""
    return classifyErrorText(content, false)
  end
  return nil
end

return {
  DEFAULT_PROFILE_ROOT = DEFAULT_PROFILE_ROOT,
  MAX_JSON_FILE_BYTES = MAX_JSON_FILE_BYTES,
  MAX_DETACHED_CHILDREN = MAX_DETACHED_CHILDREN,
  MAX_MESSAGE_FILES = MAX_MESSAGE_FILES,
  TRANSCRIPT_MAX_TAIL_BYTES = TRANSCRIPT_MAX_TAIL_BYTES,
  MAX_ERROR_PAYLOAD_BYTES = MAX_ERROR_PAYLOAD_BYTES,
  resolveProfileRoot = resolveProfileRoot,
  classifyErrorText = classifyErrorText,
  readLastStepIndex = readLastStepIndex,
  readStepError = readStepError,
  readTranscriptWatermark = readTranscriptWatermark,
  readLastTranscriptError = readLastTranscriptError,
  decodeUtf8 = decodeUtf8,
  parseModelsOutput = parseModelsOutput,
  parseMcpListOutput = parseMcpListOutput,
  readMcpServers = readMcpServers,
  detachedLaunchCallId = detachedLaunchCallId,
  activeSubagentCalls = activeSubagentCalls,
  parseLastTranscriptLine = parseLastTranscriptLine,
  hasPendingReply = hasPendingReply,
  hasLiveDiskBackgroundWork = hasLiveDiskBackgroundWork,
}
