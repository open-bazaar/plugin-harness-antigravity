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
    local cacheDir = managedPath(profileRoot, { "mcp" }, true)
    if cacheDir then
      pcall(function()
        local serverDirs = fs.readDir(cacheDir) or {}
        table.sort(serverDirs, function(a, b)
          return tostring(a and a.name or "") < tostring(b and b.name or "")
        end)
        for _, dir in ipairs(serverDirs) do
          if type(dir) == "table" and dir.isDir and toolsByServer[dir.name] ~= nil then
            local serverPath = managedPath(profileRoot, { "mcp", dir.name }, true)
            if serverPath then
              local toolFiles = fs.readDir(serverPath) or {}
              table.sort(toolFiles, function(a, b)
                return tostring(a and a.name or "") < tostring(b and b.name or "")
              end)
              local bucket = toolsByServer[dir.name]
              for _, file in ipairs(toolFiles) do
                if type(file) == "table" and not file.isDir and endsWith(file.name, ".json") then
                  local schema = readJsonFile(serverPath .. "/" .. file.name)
                  if isPlainObject(schema) and type(schema.name) == "string" and schema.name ~= "" then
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
      end)
    end
  end

  local servers = makeArray({})
  for _, name in ipairs(order) do
    local status = configured[name]
    servers[#servers + 1] = {
      name = name,
      status = status == "disabled" and "disabled" or "enabled",
      tools = makeArray(toolsByServer[name] or {}),
    }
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

-- Minimal read-only SQLite 3 table B-tree + WAL reader for conversations/<id>.db `steps` table
-- (0.3 I13 parity without requiring a native SQLite driver in the sandboxed plugin runtime).
local function openStepsSqlite(dbPath)
  if not fs or type(fs.readFile) ~= "function" then
    return nil
  end
  local okDb, rawDb = pcall(fs.readFile, dbPath)
  if not okDb or type(rawDb) ~= "string" or #rawDb < 100 or rawDb:sub(1, 16) ~= "SQLite format 3\0" then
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

  local pageSize = u16be(rawDb, 17)
  if pageSize == 1 then pageSize = 65536 end
  if pageSize < 512 or (pageSize & (pageSize - 1)) ~= 0 then
    return nil
  end
  local reserved = string.byte(rawDb, 21) or 0
  local usableSize = pageSize - reserved
  if usableSize < 480 then
    return nil
  end

  -- Overlay committed WAL frames if conversations/<id>.db-wal exists and is not a symlink.
  local walPages = {}
  local walPath = dbPath .. "-wal"
  local walSt = safeLstat(walPath)
  if walSt and walSt.exists and not walSt.isSymlink and not walSt.isDir then
    local okWal, rawWal = pcall(fs.readFile, walPath)
    if okWal and type(rawWal) == "string" and #rawWal >= 32 then
      local magic = u32be(rawWal, 1)
      local walPageSize = u32be(rawWal, 9)
      if (magic == 0x377F0682 or magic == 0x377F0683) and walPageSize == pageSize then
        local salt1 = u32be(rawWal, 17)
        local salt2 = u32be(rawWal, 21)
        local frameLen = 24 + pageSize
        local pending = {}
        local pos = 33
        while pos + frameLen - 1 <= #rawWal do
          local fPage = u32be(rawWal, pos)
          local fDbSize = u32be(rawWal, pos + 4)
          local fSalt1 = u32be(rawWal, pos + 8)
          local fSalt2 = u32be(rawWal, pos + 12)
          if fSalt1 ~= salt1 or fSalt2 ~= salt2 or fPage == 0 then
            break
          end
          pending[fPage] = rawWal:sub(pos + 24, pos + 24 + pageSize - 1)
          if fDbSize > 0 then
            for pg, bytes in pairs(pending) do
              walPages[pg] = bytes
            end
            pending = {}
          end
          pos = pos + frameLen
        end
      end
    end
  end

  local function getPage(pgNo)
    if not pgNo or pgNo < 1 then
      return nil
    end
    local wp = walPages[pgNo]
    if wp then
      return wp
    end
    local startByte = (pgNo - 1) * pageSize + 1
    if startByte + pageSize - 1 > #rawDb then
      return nil
    end
    return rawDb:sub(startByte, startByte + pageSize - 1)
  end

  local function readPayload(pageBuf, startPos, payloadSize, maxBytes)
    local want = payloadSize
    if maxBytes and want > maxBytes then
      want = maxBytes
    end
    local maxLocal = usableSize - 35
    local minLocal = ((usableSize - 12) * 32) // 255 - 23
    local localSize = payloadSize
    if payloadSize > maxLocal then
      local k = minLocal + ((payloadSize - minLocal) % (usableSize - 4))
      localSize = (k <= maxLocal) and k or minLocal
    end
    local firstTake = math.min(localSize, want)
    local chunks = { pageBuf:sub(startPos, startPos + firstTake - 1) }
    local got = #chunks[1]
    if got >= want or payloadSize <= maxLocal then
      return table.concat(chunks)
    end
    local ovPage = u32be(pageBuf, startPos + localSize)
    local hops = 0
    while ovPage ~= 0 and got < want and hops < 1024 do
      hops = hops + 1
      local ovBuf = getPage(ovPage)
      if not ovBuf then
        break
      end
      ovPage = u32be(ovBuf, 1)
      local take = math.min(usableSize - 4, want - got)
      chunks[#chunks + 1] = ovBuf:sub(5, 5 + take - 1)
      got = got + take
    end
    return table.concat(chunks)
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

  local MAX_CELL_READ = 4 * 1024 * 1024

  local function readRecordHeader(buf, p2, payloadSize)
    local probe = readPayload(buf, p2, payloadSize, 512)
    local hdrSize, pos = readVarint(probe, 1)
    if not hdrSize or hdrSize < 1 then
      return nil, nil, nil
    end
    if hdrSize > #probe then
      if hdrSize > 65536 then
        return nil, nil, nil
      end
      probe = readPayload(buf, p2, payloadSize, hdrSize)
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
      if wantEnd > MAX_CELL_READ then
        return nil
      end
      local data = (wantEnd <= #probe) and probe or readPayload(buf, p2, payloadSize, wantEnd)
      if wantEnd > #data then
        return nil
      end
      return readSignedInt(data, offset, byteLen)
    end
    return nil
  end

  local function readColumnBytes(buf, p2, payloadSize, targetCol, maxColBytes)
    -- Read enough of the record header to locate targetCol's exact byte offset and length.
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
    local wantEnd = offset + take - 1
    if wantEnd > MAX_CELL_READ then
      return ""
    end
    local full = (wantEnd <= #probe) and probe or readPayload(buf, p2, payloadSize, wantEnd)
    if offset > #full then
      return ""
    end
    return full:sub(offset, math.min(#full, wantEnd))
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
  local convPath = profileRoot .. "/conversations"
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
    local highest = -1
    db.walkSteps(function(rowIdx)
      if rowIdx > highest then
        highest = rowIdx
      end
    end)
    return highest
  end)
  if not ok then
    return nil
  end
  return maxIdx
end

local function readStepError(sessionId, afterIndex, profileRoot)
  if afterIndex == nil then
    return nil
  end
  if profileRoot == nil then
    profileRoot = DEFAULT_PROFILE_ROOT
  end
  local validId = validSessionId(sessionId)
  if not validId then
    return nil
  end
  local dbPath = managedPath(profileRoot, { "conversations", validId .. ".db" }, false)
  if not dbPath then
    return nil
  end
  local ok, outcome = pcall(function()
    local db = openStepsSqlite(dbPath)
    if not db then
      return nil
    end
    local bestIdx = afterIndex
    local bestBuf, bestP2, bestSize = nil, nil, nil
    db.walkSteps(function(rowIdx, buf, p2, payloadSize)
      if rowIdx > bestIdx then
        bestIdx = rowIdx
        bestBuf = buf
        bestP2 = p2
        bestSize = payloadSize
      end
    end)
    if not bestBuf then
      return nil
    end
    local bestType = db.readStepType(bestBuf, bestP2, bestSize)
    if bestType ~= ERROR_STEP_TYPE then
      return nil
    end
    local rawPayload = db.readStepPayload(bestBuf, bestP2, bestSize, MAX_ERROR_PAYLOAD_BYTES)
    local text = ""
    if type(rawPayload) == "string" and rawPayload ~= "" then
      text = decodeUtf8(rawPayload:sub(1, MAX_ERROR_PAYLOAD_BYTES), false)
    end
    return classifyErrorText(text, true)
  end)
  if not ok then
    return nil
  end
  return outcome
end

local function readLastTranscriptError(sessionId, profileRoot)
  if profileRoot == nil then
    profileRoot = DEFAULT_PROFILE_ROOT
  end
  local validId = validSessionId(sessionId)
  if not validId then
    return nil
  end
  local step = readLastTranscriptStep(profileRoot, validId)
  if not step then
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
