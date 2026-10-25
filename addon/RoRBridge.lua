RoRBridge = RoRBridge or {}

RoRBridge.settings = {
	pollIntervalSeconds = 0.5,
	heartbeatIntervalSeconds = 2.0,
	requestCsvPath = "logs/rormcp_requests.csv",
	resultLogPath = "logs/rormcp_results.log",
	statusLogPath = "logs/rormcp_status.log",
	resultDataDir = "logs",
	resultLogName = "RoRBridgeResults",
	statusLogName = "RoRBridgeStatus",
	protocolVersion = 1,
	-- Wrapped /script command length budget (SendChatText bottleneck; no loadstring).
	maxScriptCommandChars = 1800,
	resultChunkChars = 180,
	startupCsvDelaySeconds = 2.0,
	chatPrefixName = "RoRBridge",
	chatPrefixColor = { 120, 220, 140 },
	printStatusToChat = true,
	-- d() breadcrumbs for UI debug log / uilog.
	printDebug = true,
}

RoRBridge._elapsed = 0
RoRBridge._heartbeatElapsed = 0
RoRBridge._sessionId = ""
RoRBridge._startedUtc = ""
RoRBridge._nextResultId = 1
RoRBridge._processedRequests = {}
RoRBridge._inflight = {}
RoRBridge._resultLogReady = false
RoRBridge._statusLogReady = false
RoRBridge._resultLogDirty = false
RoRBridge._statusLogDirty = false
RoRBridge._startupCsvDelayLeft = nil
RoRBridge._lastRequestId = ""
RoRBridge._enabled = false
RoRBridge._chatPrefixCache = nil
RoRBridge.RequestRows = {}
RoRBridge.PayloadChunkRows = {}

local BASE64_CHARS = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"

local function toWide(value)
	if value == nil then
		return L""
	end
	if type(value) == "wstring" then
		return value
	end
	return towstring(tostring(value))
end

local function toString(value)
	if value == nil then
		return ""
	end
	if WStringToString and type(value) == "wstring" then
		return WStringToString(value)
	end
	return tostring(value)
end

local function makeColorLink(text, color)
	local label = toString(text)
	local red, green, blue = 255, 255, 255
	if type(color) == "table" then
		red = tonumber(color[1]) or red
		green = tonumber(color[2]) or green
		blue = tonumber(color[3]) or blue
	end
	return string.format("<LINK data=\"0\" color=\"%d,%d,%d\" text=\"%s\">", red, green, blue, label)
end

local function escapeCsv(value)
	local text = tostring(value or "")
	if string.find(text, '[,\"\r\n]') then
		text = string.gsub(text, '\"', '\"\"')
		return '\"' .. text .. '\"'
	end
	return text
end

local function escapeJsonString(text)
	local escaped = tostring(text or "")
	escaped = string.gsub(escaped, "\\", "\\\\")
	escaped = string.gsub(escaped, "\"", "\\\"")
	escaped = string.gsub(escaped, "\b", "\\b")
	escaped = string.gsub(escaped, "\f", "\\f")
	escaped = string.gsub(escaped, "\n", "\\n")
	escaped = string.gsub(escaped, "\r", "\\r")
	escaped = string.gsub(escaped, "\t", "\\t")
	return escaped
end

local function isArray(value)
	if type(value) ~= "table" then
		return false
	end
	local count = 0
	local maxIndex = 0
	for key in pairs(value) do
		if type(key) ~= "number" or key < 1 or math.floor(key) ~= key then
			return false
		end
		count = count + 1
		if key > maxIndex then
			maxIndex = key
		end
	end
	return count == maxIndex
end

local function encodeJsonValue(value, depth)
	depth = depth or 0
	if depth > 6 then
		return "\"<maxdepth>\""
	end

	local valueType = type(value)
	if value == nil then
		return "null"
	end
	if valueType == "boolean" then
		return value and "true" or "false"
	end
	if valueType == "number" then
		return tostring(value)
	end
	if valueType == "string" or valueType == "wstring" then
		return string.format("\"%s\"", escapeJsonString(toString(value)))
	end
	if valueType ~= "table" then
		return string.format("\"%s\"", escapeJsonString(tostring(value)))
	end

	if isArray(value) then
		local parts = {}
		-- Bag dumps etc. need headroom; still cap to avoid runaway TextLog payloads.
		local limit = math.min(#value, 200)
		for index = 1, limit do
			parts[#parts + 1] = encodeJsonValue(value[index], depth + 1)
		end
		if #value > limit then
			parts[#parts + 1] = "\"...\""
		end
		return "[" .. table.concat(parts, ",") .. "]"
	end

	local keys = {}
	for key in pairs(value) do
		keys[#keys + 1] = tostring(key)
	end
	table.sort(keys)
	local parts = {}
	local limit = math.min(#keys, 80)
	for index = 1, limit do
		local key = keys[index]
		parts[#parts + 1] = string.format("\"%s\":%s", escapeJsonString(key), encodeJsonValue(value[key], depth + 1))
	end
	if #keys > limit then
		parts[#parts + 1] = "\"...\":\"truncated\""
	end
	return "{" .. table.concat(parts, ",") .. "}"
end

local function base64Encode(data)
	local text = tostring(data or "")
	return ((text:gsub(".", function(char)
		local byte = char:byte()
		local bits = ""
		for shift = 8, 1, -1 do
			if byte % (2 ^ shift) - byte % (2 ^ (shift - 1)) > 0 then
				bits = bits .. "1"
			else
				bits = bits .. "0"
			end
		end
		return bits
	end) .. "0000"):gsub("%d%d%d?%d?%d?%d?", function(chunk)
		if #chunk < 6 then
			return ""
		end
		local index = 0
		for position = 1, 6 do
			if chunk:sub(position, position) == "1" then
				index = index + 2 ^ (6 - position)
			end
		end
		return BASE64_CHARS:sub(index + 1, index + 1)
	end) .. ({ "", "==", "=" })[#text % 3 + 1])
end

local function base64Decode(data)
	local text = tostring(data or "")
	text = string.gsub(text, "[^" .. BASE64_CHARS .. "=]", "")
	local bits = text:gsub(".", function(char)
		if char == "=" then
			return ""
		end
		local offset = BASE64_CHARS:find(char, 1, true)
		if not offset then
			return ""
		end
		local value = offset - 1
		local chunk = ""
		for shift = 6, 1, -1 do
			if value % (2 ^ shift) - value % (2 ^ (shift - 1)) > 0 then
				chunk = chunk .. "1"
			else
				chunk = chunk .. "0"
			end
		end
		return chunk
	end)
	return bits:gsub("%d%d%d?%d?%d?%d?%d?%d?", function(chunk)
		if #chunk ~= 8 then
			return ""
		end
		local value = 0
		for position = 1, 8 do
			if chunk:sub(position, position) == "1" then
				value = value + 2 ^ (8 - position)
			end
		end
		return string.char(value)
	end)
end

local function splitWords(text)
	local words = {}
	for token in string.gmatch(tostring(text or ""), "%S+") do
		words[#words + 1] = token
	end
	return words
end

local function parseToggleWord(word)
	local normalized = string.lower(tostring(word or ""))
	if normalized == "on" or normalized == "true" or normalized == "1" then
		return true
	end
	if normalized == "off" or normalized == "false" or normalized == "0" then
		return false
	end
	return nil
end

local function nowSeconds()
	if GetGameTime then
		local ok, value = pcall(GetGameTime)
		if ok and value then
			return tonumber(value) or 0
		end
	end
	return 0
end

local function nowUtcText()
	-- Best-effort UTC stamp for host heartbeat age checks.
	if GetTimeDate then
		local ok, text = pcall(GetTimeDate)
		if ok and text then
			return toString(text)
		end
	end
	return tostring(math.floor(nowSeconds()))
end

local function nowEpochMs()
	-- WAR lacks portable epoch; host treats missing/stale carefully.
	-- Prefer a monotonic-ish ms derived from GetGameTime when available.
	local seconds = nowSeconds()
	if seconds > 1000000000 then
		return math.floor(seconds * 1000)
	end
	-- Fallback: accumulate from session start using OnUpdate dt wall.
	if not RoRBridge._wallAnchor then
		RoRBridge._wallAnchor = { game = seconds, wallMs = 0 }
	end
	local delta = seconds - (RoRBridge._wallAnchor.game or seconds)
	if delta < 0 then
		delta = 0
	end
	return math.floor((RoRBridge._wallMs or 0) + delta * 1000)
end

function RoRBridge.GetChatPrefix()
	if RoRBridge._chatPrefixCache then
		return RoRBridge._chatPrefixCache
	end
	local colored = makeColorLink(RoRBridge.settings.chatPrefixName or "RoRBridge", RoRBridge.settings.chatPrefixColor)
	RoRBridge._chatPrefixCache = toWide("[" .. colored .. "] ")
	return RoRBridge._chatPrefixCache
end

function RoRBridge.ChatPrint(message, force)
	if not force and not RoRBridge.settings.printStatusToChat then
		return
	end
	local output = RoRBridge.GetChatPrefix() .. toWide(message)
	if EA_ChatWindow and EA_ChatWindow.Print then
		EA_ChatWindow.Print(output)
		return
	end
	if TextLogAddEntry then
		TextLogAddEntry("Chat", 0, output)
	end
end

function RoRBridge.Debug(message)
	if not RoRBridge.settings.printDebug then
		return
	end
	local text = "[RoRBridge] " .. tostring(message or "")
	if type(d) == "function" then
		d(text)
		return
	end
	if type(DEBUG) == "function" then
		DEBUG(toWide(text))
	end
end

function RoRBridge.SetDebugEnabled(enabled)
	RoRBridgeSaved = RoRBridgeSaved or {}
	RoRBridgeSaved.printDebug = enabled and true or false
	RoRBridge.settings.printDebug = RoRBridgeSaved.printDebug
	RoRBridge.Debug(RoRBridge.settings.printDebug and "debug on" or "debug off")
	RoRBridge.ChatPrint(
		RoRBridge.settings.printDebug and "Debug d() logging on." or "Debug d() logging off.",
		true
	)
end

function RoRBridge.ApplySavedSettings()
	RoRBridgeSaved = RoRBridgeSaved or {}
	if RoRBridgeSaved.enabled == nil then
		RoRBridgeSaved.enabled = false
	end
	if RoRBridgeSaved.printStatusToChat == nil then
		RoRBridgeSaved.printStatusToChat = true
	end
	if RoRBridgeSaved.printDebug == nil then
		RoRBridgeSaved.printDebug = true
	end
	RoRBridge._enabled = RoRBridgeSaved.enabled and true or false
	RoRBridge.settings.printStatusToChat = RoRBridgeSaved.printStatusToChat and true or false
	RoRBridge.settings.printDebug = RoRBridgeSaved.printDebug and true or false
end

function RoRBridge.SetEnabled(enabled)
	RoRBridgeSaved = RoRBridgeSaved or {}
	RoRBridgeSaved.enabled = enabled and true or false
	RoRBridge._enabled = RoRBridgeSaved.enabled
	RoRBridge.Debug("SetEnabled " .. tostring(RoRBridge._enabled))
	RoRBridge.ChatPrint(RoRBridge._enabled and "Enabled — accepting MCP requests." or "Disabled — ignoring MCP requests.", true)
	RoRBridge.WriteHeartbeat(true)
end

function RoRBridge.IsEnabled()
	return RoRBridge._enabled and true or false
end

function RoRBridge.EnsureResultLog()
	if RoRBridge._resultLogReady then
		return true
	end
	RoRBridge.Debug("EnsureResultLog: create " .. tostring(RoRBridge.settings.resultLogPath))
	if not TextLogCreate then
		RoRBridge.Debug("EnsureResultLog: TextLogCreate missing")
		return false
	end
	TextLogCreate(RoRBridge.settings.resultLogName, 4000)
	TextLogAddFilterType(RoRBridge.settings.resultLogName, 1, L"")
	TextLogSetEnabled(RoRBridge.settings.resultLogName, true)
	local okSave = true
	if type(pcall) == "function" then
		okSave = pcall(
			TextLogSetIncrementalSaving,
			RoRBridge.settings.resultLogName,
			true,
			StringToWString(RoRBridge.settings.resultLogPath)
		)
	else
		TextLogSetIncrementalSaving(
			RoRBridge.settings.resultLogName,
			true,
			StringToWString(RoRBridge.settings.resultLogPath)
		)
	end
	if not okSave then
		RoRBridge._resultLogReady = false
		RoRBridge.Debug("EnsureResultLog: TextLogSetIncrementalSaving failed")
		return false
	end
	RoRBridge._resultLogReady = true
	RoRBridge.Debug("EnsureResultLog: ready")
	return true
end

function RoRBridge.EnsureStatusLog()
	if RoRBridge._statusLogReady then
		return true
	end
	RoRBridge.Debug("EnsureStatusLog: create " .. tostring(RoRBridge.settings.statusLogPath))
	if not TextLogCreate then
		RoRBridge.Debug("EnsureStatusLog: TextLogCreate missing")
		return false
	end
	TextLogCreate(RoRBridge.settings.statusLogName, 500)
	TextLogAddFilterType(RoRBridge.settings.statusLogName, 1, L"")
	TextLogSetEnabled(RoRBridge.settings.statusLogName, true)
	local okSave = true
	if type(pcall) == "function" then
		okSave = pcall(
			TextLogSetIncrementalSaving,
			RoRBridge.settings.statusLogName,
			true,
			StringToWString(RoRBridge.settings.statusLogPath)
		)
	else
		TextLogSetIncrementalSaving(
			RoRBridge.settings.statusLogName,
			true,
			StringToWString(RoRBridge.settings.statusLogPath)
		)
	end
	if not okSave then
		RoRBridge._statusLogReady = false
		RoRBridge.Debug("EnsureStatusLog: TextLogSetIncrementalSaving failed")
		return false
	end
	RoRBridge._statusLogReady = true
	RoRBridge.Debug("EnsureStatusLog: ready")
	return true
end

function RoRBridge.FlushDirtyLogs()
	-- TextLogSaveLog(string, wstring) — second arg required (LibQuery uses empty wstring).
	if RoRBridge._resultLogDirty and TextLogSaveLog then
		RoRBridge.Debug("FlushDirtyLogs: results")
		pcall(TextLogSaveLog, RoRBridge.settings.resultLogName, toWide(""))
		RoRBridge._resultLogDirty = false
	end
	if RoRBridge._statusLogDirty and TextLogSaveLog then
		RoRBridge.Debug("FlushDirtyLogs: status")
		pcall(TextLogSaveLog, RoRBridge.settings.statusLogName, toWide(""))
		RoRBridge._statusLogDirty = false
	end
end

function RoRBridge.WriteHeartbeat(force)
	if not RoRBridge.EnsureStatusLog() then
		RoRBridge.Debug("WriteHeartbeat: status log not ready")
		return
	end
	local row = table.concat({
		escapeCsv(1),
		escapeCsv(RoRBridge._sessionId),
		escapeCsv(RoRBridge._startedUtc),
		escapeCsv(nowUtcText()),
		escapeCsv(nowEpochMs()),
		escapeCsv(RoRBridge.settings.protocolVersion),
		escapeCsv(RoRBridge._enabled and "true" or "false"),
		escapeCsv(RoRBridge._lastRequestId or ""),
	}, ",")
	if TextLogAddEntry then
		TextLogAddEntry(RoRBridge.settings.statusLogName, 1, toWide(row))
		RoRBridge._statusLogDirty = true
		if force then
			RoRBridge.Debug(
				"WriteHeartbeat force enabled="
					.. tostring(RoRBridge._enabled)
					.. " lastRequest="
					.. tostring(RoRBridge._lastRequestId or "")
			)
			RoRBridge.FlushDirtyLogs()
		end
	end
end

function RoRBridge.LoadChunkedPayload(relativeName)
	if relativeName == nil or tostring(relativeName) == "" then
		return nil
	end
	local path = tostring(RoRBridge.settings.resultDataDir or "logs") .. "/" .. tostring(relativeName)
	RoRBridge.Debug("LoadChunkedPayload: " .. path)
	if not BuildTableFromCSV then
		RoRBridge.Debug("LoadChunkedPayload: BuildTableFromCSV missing")
		return nil
	end
	RoRBridge.PayloadChunkRows = {}
	local okLoad, loadResult = pcall(BuildTableFromCSV, path, "RoRBridge.PayloadChunkRows")
	if not okLoad or loadResult == false then
		RoRBridge.Debug("LoadChunkedPayload: failed ok=" .. tostring(okLoad) .. " result=" .. tostring(loadResult))
		return nil
	end
	local chunks = {}
	for _, row in pairs(RoRBridge.PayloadChunkRows or {}) do
		local seq = tonumber(row.Seq or row.seq or row[2])
		local chunk = row.Chunk or row.chunk or row[3]
		if seq == nil then
			local idNum = tonumber(row.ID or row.id or row[1])
			if idNum ~= nil then
				seq = idNum - 1
			end
		end
		if seq ~= nil and chunk ~= nil and tostring(chunk) ~= "Chunk" then
			chunks[#chunks + 1] = { seq = seq, chunk = tostring(chunk) }
		end
	end
	table.sort(chunks, function(a, b)
		return a.seq < b.seq
	end)
	local parts = {}
	for index = 1, #chunks do
		parts[#parts + 1] = chunks[index].chunk
	end
	local joined = table.concat(parts, "")
	RoRBridge.Debug("LoadChunkedPayload: chunks=" .. tostring(#chunks) .. " chars=" .. tostring(#joined))
	return joined
end

function RoRBridge.WriteResultChunks(requestId, status, errorText, payloadJson)
	if not RoRBridge.EnsureResultLog() then
		RoRBridge.Debug("WriteResultChunks: result log not ready")
		return
	end
	local b64 = base64Encode(payloadJson or "")
	local chunkSize = tonumber(RoRBridge.settings.resultChunkChars) or 180
	if chunkSize < 32 then
		chunkSize = 32
	end
	local total = 1
	if #b64 > 0 then
		total = math.floor((#b64 + chunkSize - 1) / chunkSize)
	end
	if total < 1 then
		total = 1
	end
	RoRBridge.Debug(
		"WriteResultChunks id="
			.. tostring(requestId)
			.. " status="
			.. tostring(status)
			.. " chunks="
			.. tostring(total)
			.. " b64="
			.. tostring(#b64)
			.. " err="
			.. tostring(errorText or "")
	)
	for seq = 0, total - 1 do
		local chunk = ""
		if #b64 > 0 then
			local startIndex = seq * chunkSize + 1
			chunk = string.sub(b64, startIndex, startIndex + chunkSize - 1)
		end
		local rowId = RoRBridge._nextResultId
		RoRBridge._nextResultId = RoRBridge._nextResultId + 1
		local row = table.concat({
			escapeCsv(rowId),
			escapeCsv(requestId),
			escapeCsv(seq == 0 and status or ""),
			escapeCsv(seq == 0 and (errorText or "") or ""),
			escapeCsv(seq),
			escapeCsv(total),
			escapeCsv(chunk),
		}, ",")
		if TextLogAddEntry then
			TextLogAddEntry(RoRBridge.settings.resultLogName, 1, toWide(row))
			RoRBridge._resultLogDirty = true
		end
	end
end

-- Called from engine /script wrapper. ok/res from pcall; optional errorText for hard failures.
function RoRBridge.Complete(requestId, ok, res, errorText)
	local id = tostring(requestId or "")
	if id == "" then
		RoRBridge.Debug("Complete: missing requestId")
		return
	end
	RoRBridge._inflight[id] = nil
	local status = "DONE"
	local err = nil
	if errorText and tostring(errorText) ~= "" then
		status = "ERROR"
		err = tostring(errorText)
	elseif not ok then
		status = "ERROR"
		err = toString(res)
	end
	RoRBridge.Debug(
		"Complete id="
			.. id
			.. " ok="
			.. tostring(ok)
			.. " status="
			.. status
			.. " err="
			.. tostring(err or "")
			.. " resType="
			.. type(res)
	)
	local payload = {
		ok = ok and true or false,
		result = ok and res or nil,
		error = err,
		requestId = id,
		protocolVersion = RoRBridge.settings.protocolVersion,
	}
	RoRBridge.WriteResultChunks(id, status, err, encodeJsonValue(payload))
	RoRBridge.FlushDirtyLogs()
end

function RoRBridge.NormalizeScriptBody(code)
	local body = tostring(code or "")
	body = string.gsub(body, "\r\n", " ")
	body = string.gsub(body, "\n", " ")
	body = string.gsub(body, "\r", " ")
	return body
end

-- SendChatText("/script …") is scanned for slash-commands. A contiguous "/say"
-- inside the payload splits ScriptCommand ('')' expected near 'say').
-- Remove "/<letter>" sequences from the Lua source while keeping meaning:
--   • in short strings: break with " .. string.char(47) .. "
--   • in code: insert a space after "/" so "/ say" is not a chat command
--     and "a/ b" remains valid division.
function RoRBridge.NeutralizeSlashesForChat(src)
	local text = tostring(src or "")
	local out = {}
	local i = 1
	local n = #text
	local state = "code" -- code | dstring | sstring | lwstring | comment

	while i <= n do
		local c = string.sub(text, i, i)
		local c2 = string.sub(text, i, i + 1)

		if state == "code" then
			if c2 == "--" then
				out[#out + 1] = "--"
				i = i + 2
				state = "comment"
			elseif c == '"' then
				out[#out + 1] = '"'
				i = i + 1
				-- WAR wstring literals look like L"…"; keep concat type-correct.
				if out[#out - 1] == "L" then
					state = "lwstring"
				else
					state = "dstring"
				end
			elseif c == "'" then
				out[#out + 1] = "'"
				i = i + 1
				state = "sstring"
			elseif c == "/" then
				local nextChar = string.sub(text, i + 1, i + 1)
				if string.find(nextChar, "%a") then
					out[#out + 1] = "/ "
				else
					out[#out + 1] = "/"
				end
				i = i + 1
			else
				out[#out + 1] = c
				i = i + 1
			end
		elseif state == "comment" then
			out[#out + 1] = c
			i = i + 1
		elseif state == "dstring" or state == "sstring" or state == "lwstring" then
			local quote = '"'
			if state == "sstring" then
				quote = "'"
			end
			if c == "\\" and i < n then
				out[#out + 1] = string.sub(text, i, i + 1)
				i = i + 2
			elseif c == quote then
				out[#out + 1] = c
				i = i + 1
				state = "code"
			elseif c == "/" then
				if state == "lwstring" then
					out[#out + 1] = "\"..towstring(string.char(47))..L\""
				else
					out[#out + 1] = quote .. "..string.char(47).." .. quote
				end
				i = i + 1
			else
				out[#out + 1] = c
				i = i + 1
			end
		else
			out[#out + 1] = c
			i = i + 1
		end
	end

	return table.concat(out)
end

function RoRBridge.BuildScriptWrap(requestId, body)
	return "do local ok,res=pcall(function() "
		.. tostring(body or "")
		.. " end) RoRBridge.Complete([["
		.. tostring(requestId or "")
		.. "]],ok,res) end"
end

-- Arbitrary Lua has no loadstring in client — only SendChatText("/script …").
-- Must be a single hop from OnUpdate: nested /script inside ScriptCommand does not re-enter.
function RoRBridge.ExecuteScript(requestId, code)
	local id = tostring(requestId or "")
	if id == "" then
		RoRBridge.Debug("ExecuteScript: missing requestId")
		return
	end
	if string.find(id, "[^%w%_%-]") then
		RoRBridge.Debug("ExecuteScript: invalid requestId " .. id)
		RoRBridge.Complete(id, false, nil, "INVALID_REQUEST_ID")
		return
	end

	local body = RoRBridge.NormalizeScriptBody(code)
	local wrap = RoRBridge.NeutralizeSlashesForChat(RoRBridge.BuildScriptWrap(id, body))
	local leaked = string.match(wrap, "/[A-Za-z]+")
	if leaked then
		RoRBridge.Debug("ExecuteScript: slash token still present: " .. tostring(leaked))
	end
	RoRBridge.Debug(
		"ExecuteScript id="
			.. id
			.. " bodyChars="
			.. tostring(#body)
			.. " wrapChars="
			.. tostring(#wrap)
			.. " sample="
			.. string.sub(wrap, 1, 80)
	)

	local maxChars = tonumber(RoRBridge.settings.maxScriptCommandChars) or 1800
	if #wrap > maxChars then
		RoRBridge.Complete(id, false, nil, "SCRIPT_TOO_LONG:" .. tostring(#wrap) .. "/" .. tostring(maxChars))
		return
	end
	if not SendChatText then
		RoRBridge.Debug("ExecuteScript: SendChatText missing")
		RoRBridge.Complete(id, false, nil, "SENDCHATTEXT_MISSING")
		return
	end

	RoRBridge._inflight[id] = true
	-- One SendChatText from OnUpdate. Slash tokens in the payload are neutralized so
	-- ScriptCommand does not split on embedded /say (etc.). Prefer native ops for chat.
	SendChatText(toWide("/" .. "script " .. wrap), L"")
end

function RoRBridge.ItemDisplayName(item)
	if type(item) ~= "table" then
		return ""
	end
	local name = item.name
	if type(name) == "wstring" and WStringToString then
		return tostring(WStringToString(name) or "")
	end
	return tostring(name or "")
end

-- Runs in addon OnUpdate context (not ScriptCommand) — GetInventoryItemData is reliable here.
--- Compact live StockPiler3 plan/brew/settings snapshot for MCP (no /script).
function RoRBridge.DumpStockPiler3Snapshot(opts)
	opts = type(opts) == "table" and opts or {}
	local SP = StockPiler3
	if type(SP) ~= "table" then
		return nil, "STOCKPILER3_MISSING"
	end

	local force = opts.forceBuild == true
	if force and SP.Planner and type(SP.Planner.Build) == "function" then
		local okBuild, buildErr = pcall(SP.Planner.Build, { force = true })
		if not okBuild then
			return nil, "SP3_BUILD_ERROR:" .. tostring(buildErr)
		end
	end

	local W = SP.Watch
	local B = SP.Brew
	local Inv = SP.Inventory
	local PS = SP.PlanSnapshot
	local Grow = SP.Grow
	local Garden = SP.Garden
	local Buy = SP.Buy

	local function callBool(obj, name, default)
		if type(obj) ~= "table" or type(obj[name]) ~= "function" then
			return default
		end
		local ok, val = pcall(obj[name])
		if not ok then
			return default
		end
		return val == true
	end

	local function callNum(obj, name)
		if type(obj) ~= "table" or type(obj[name]) ~= "function" then
			return nil
		end
		local ok, val = pcall(obj[name])
		if not ok then
			return nil
		end
		return tonumber(val)
	end

	local plan = nil
	if PS and type(PS.Get) == "function" then
		local okPlan, got = pcall(PS.Get)
		if okPlan then
			plan = got
		end
	end

	local rowsOut = {}
	local rows = type(plan) == "table" and plan.rows or nil
	if type(rows) == "table" then
		local limit = math.min(#rows, 40)
		for i = 1, limit do
			local r = rows[i]
			if type(r) == "table" then
				rowsOut[#rowsOut + 1] = {
					i = i,
					name = toString(r.name or r.potionKey or r.id or "?"),
					key = toString(r.potionRecipeKey or r.potionKey or r.id or ""),
					status = toString(r.statusKey or ""),
					statusText = toString(r.statusText or ""),
					have = tonumber(r.potionHave) or 0,
					target = tonumber(r.potionMin or r.target) or 0,
					deficit = tonumber(r.potionDeficit) or 0,
					craftable = tonumber(r.craftable) or 0,
					craftsNeeded = tonumber(r.craftsNeeded) or 0,
					shared = r.craftableShared == true,
					autoGrow = r.autoGrow == true,
					kind = toString(r.kind or (r.isPlantWatch and "plant") or "potion"),
				}
			end
		end
	end

	local session = nil
	if B and type(B.GetSession) == "function" then
		local okS, sess = pcall(B.GetSession)
		if okS and type(sess) == "table" then
			session = {
				phase = toString(sess.phase or "idle"),
				source = toString(sess.source or ""),
				name = toString(sess.name or ""),
				busy = B.IsBusy and callBool(B, "IsBusy", false) or false,
			}
		end
	end

	local flasks = nil
	if Inv and type(Inv.CountByUid) == "function" then
		-- Common Artisan's / Fabricated vial uids used by SP3.
		local uids = { 190543, 84904, 84901, 190544 }
		flasks = {}
		for i = 1, #uids do
			local uid = uids[i]
			local okC, n = pcall(Inv.CountByUid, uid)
			flasks[tostring(uid)] = (okC and tonumber(n)) or 0
		end
	end

	local emptyPlots = nil
	if Grow and type(Grow.CountEmptyPlots) == "function" then
		emptyPlots = callNum(Grow, "CountEmptyPlots")
	elseif Garden and type(Garden.CountEmptyPlots) == "function" then
		emptyPlots = callNum(Garden, "CountEmptyPlots")
	end

	local buyJobs = nil
	if Buy and type(Buy.CollectBuyJobs) == "function" then
		local okJ, jobs = pcall(Buy.CollectBuyJobs)
		if okJ and type(jobs) == "table" then
			buyJobs = {}
			local jlim = math.min(#jobs, 12)
			for i = 1, jlim do
				local j = jobs[i]
				if type(j) == "table" then
					buyJobs[#buyJobs + 1] = {
						uid = tonumber(j.uid or j.uniqueID) or 0,
						deficit = tonumber(j.deficit) or 0,
						role = toString(j.role or ""),
						label = toString(j.label or j.name or ""),
					}
				end
			end
		end
	end

	return {
		ok = true,
		version = toString(SP.Version),
		forcedBuild = force,
		settings = {
			optimistic = callBool(W, "IsOptimisticOutcomeEstimate", true),
			autoGrow = callBool(W, "IsAutoGrowEnabled", false),
			autoBuy = callBool(W, "IsAutoBuyEnabled", false),
			autoBrew = callBool(W, "IsAutoBrewEnabled", false),
			seedBuffer = callBool(W, "IsSeedBufferEnabled", true),
			seedBufferMin = callNum(W, "GetSeedBufferMin"),
			upgradeSeeds = callBool(SP.UpgradeSeed, "IsEnabled", false),
		},
		gens = {
			snap = callNum(Inv, "GetSnapGen"),
			watch = callNum(W, "GetGen"),
			plan = type(plan) == "table" and tonumber(plan.planGen) or nil,
			cacheKey = type(plan) == "table" and toString(plan.cacheKey or "") or "",
		},
		brew = {
			hasReady = callBool(B, "HasReadyToCraft", false),
			canBrew = callBool(B, "CanBrewNow", false),
			session = session,
		},
		grow = {
			emptyPlots = emptyPlots,
			bufferSatisfied = callBool(Grow, "IsSeedBufferSatisfied", nil),
		},
		flasks = flasks,
		buyJobs = buyJobs,
		rowCount = #rowsOut,
		rows = rowsOut,
	}, nil
end

function RoRBridge.DumpBags(maxItems)
	local limit = tonumber(maxItems) or 80
	if limit < 1 then
		limit = 1
	end
	if limit > 200 then
		limit = 200
	end
	if type(GetInventoryItemData) ~= "function" then
		return nil, "GETINVENTORYITEMDATA_MISSING"
	end
	local ok, items = pcall(GetInventoryItemData)
	if not ok then
		return nil, "GETINVENTORYITEMDATA_ERROR:" .. tostring(items)
	end
	local out = {}
	local n = 0
	local slots = 0
	if type(items) == "table" then
		-- Prefer array order when present (BagOMatic style).
		local count = #items
		if count > 0 then
			slots = count
			for slot = 1, count do
				local item = items[slot]
				if type(item) == "table" and item.uniqueID and item.uniqueID ~= 0 then
					n = n + 1
					out[n] = {
						slot = slot,
						name = RoRBridge.ItemDisplayName(item),
						stack = tonumber(item.stackCount) or 1,
						uniqueID = item.uniqueID,
					}
					if n >= limit then
						break
					end
				end
			end
		else
			for slot, item in pairs(items) do
				slots = slots + 1
				if type(item) == "table" and item.uniqueID and item.uniqueID ~= 0 then
					n = n + 1
					out[n] = {
						slot = tonumber(slot) or slot,
						name = RoRBridge.ItemDisplayName(item),
						stack = tonumber(item.stackCount) or 1,
						uniqueID = item.uniqueID,
					}
					if n >= limit then
						break
					end
				end
			end
		end
	end
	return {
		count = n,
		slotsScanned = slots,
		truncated = n >= limit,
		items = out,
	}, nil
end

local OP_ACTIVITY = {
	["bridge.ping"] = "Ping",
	["bags.dump"] = "Reading bags",
	["chat.send"] = "Sending chat",
	["script.run"] = "Running a script",
	["sp3.snapshot"] = "Reading StockPiler3",
	["sp3.force_build"] = "Rebuilding StockPiler3 plan",
	["sp3.probe"] = "Reading StockPiler3 test state",
}

--- Numbers and plain strings only. Used by the MCP test probe (OnUpdate, no /script).
function RoRBridge.DumpTestProbe()
	local SP = StockPiler3
	if type(SP) ~= "table" then
		return nil, "STOCKPILER3_MISSING"
	end
	local out = { version = tostring(SP.Version or "") }

	local function take(key, fn)
		local ok, val = pcall(fn)
		if ok then
			out[key] = val
		else
			out[key] = "ERR"
		end
	end

	take("skills", function()
		local SU = SP.SkillUp
		return {
			cult = SU and SU.GetCultSkill and tonumber(SU.GetCultSkill()) or 0,
			apo = SU and SU.GetApoSkill and tonumber(SU.GetApoSkill()) or 0,
			cultOn = SU and SU.IsCultToggleOn and SU.IsCultToggleOn() == true,
			apoOn = SU and SU.IsApoToggleOn and SU.IsApoToggleOn() == true,
			cultRow = SU and SU.WantCultWatchRow and SU.WantCultWatchRow() == true,
			apoRow = SU and SU.WantApoWatchRow and SU.WantApoWatchRow() == true,
		}
	end)

	take("plots", function()
		local plots = {}
		for n = 1, 4 do
			local info = type(GetCultivationInfo) == "function" and GetCultivationInfo(n) or nil
			local seed = 0
			if type(info) == "table" and type(info.Seed) == "table" then
				seed = tonumber(info.Seed.uniqueID) or 0
			end
			plots[#plots + 1] = {
				n = n,
				stage = type(info) == "table" and (tonumber(info.StageNum) or -1) or -1,
				seed = seed,
			}
		end
		return plots
	end)

	take("grow", function()
		local G = SP.Grow
		local Sch = SP.Scheduler
		local cached = G and G._cachedPlantJob
		return {
			stuck = G and G.ShortClimbPending and G.ShortClimbPending() == true,
			empty = G and G.CountEmptyPlots and tonumber(G.CountEmptyPlots()) or 0,
			probed = G and G._plantJobProbed == true,
			nilGen = G and tonumber(G._plantNilPlanGen),
			hasJob = type(cached) == "table",
			arm = Sch and Sch._armPlantNext == true,
			armedDue = Sch and Sch._armedPlantDue == true,
		}
	end)

	take("brew", function()
		local SU = SP.SkillUp
		local recipe, why, parts = nil, nil, nil
		if SU and SU.BuildApoBrewRecipe then
			recipe, why, parts = SU.BuildApoBrewRecipe()
		end
		local mainUid, stabUid, resin = 0, 0, false
		if type(parts) == "table" then
			mainUid = tonumber(parts.main and parts.main.uid) or 0
			stabUid = tonumber(parts.stabilizer and parts.stabilizer.uid) or 0
			resin = type(parts.stabilizer) == "table" and parts.stabilizer.resin == true
		end
		local stabs = {}
		if SU and SU.ListApoBagMaterials then
			local list = SU.ListApoBagMaterials("stabilizer") or {}
			for i = 1, math.min(#list, 8) do
				local e = list[i]
				stabs[#stabs + 1] = {
					uid = tonumber(e.uid) or 0,
					count = tonumber(e.count) or 0,
					resin = e.resin == true,
				}
			end
		end
		return {
			why = tostring(why or ""),
			hasRecipe = type(recipe) == "table",
			mainUid = mainUid,
			stabUid = stabUid,
			resin = resin,
			stabs = stabs,
		}
	end)

	take("rows", function()
		local PS = SP.PlanSnapshot
		local plan = PS and PS.Get and PS.Get() or nil
		local rows = type(plan) == "table" and plan.rows or {}
		local demand = SP.Planner and SP.Planner._lastDemand
		local demandCount = 0
		if type(demand) == "table" then
			for _ in pairs(demand) do
				demandCount = demandCount + 1
			end
		end
		local list = {}
		for i = 1, math.min(#rows, 12) do
			local row = rows[i]
			if type(row) == "table" then
				list[#list + 1] = {
					key = tostring(row.potionKey or row.id or ""),
					status = tostring(row.statusKey or ""),
					deficit = tonumber(row.potionDeficit) or 0,
					seed = tonumber(row.seedUid) or 0,
				}
			end
		end
		return { planGen = type(plan) == "table" and tonumber(plan.planGen) or 0, demand = demandCount, rows = list }
	end)

	take("apo", function()
		local AA = SP.ApothecaryAdapter
		local name = "ApothecaryWindow"
		local showing = false
		if type(WindowGetShowing) == "function" and type(DoesWindowExist) == "function" then
			showing = DoesWindowExist(name) and WindowGetShowing(name) == true
		end
		return {
			showing = showing,
			parked = AA and AA._apoParked == true,
			echo = AA and AA._echoPending == true,
			suppress = AA and AA._suppressEngineShow == true,
		}
	end)

	return out
end

function RoRBridge.OptionString(optionsB64, key)
	local raw = base64Decode(tostring(optionsB64 or ""))
	if raw == "" or key == nil or key == "" then
		return ""
	end
	local value = string.match(raw, '"' .. tostring(key) .. '"%s*:%s*"([^"]*)"')
	return value or ""
end

function RoRBridge.AnnounceRequest(operation, optionsB64)
	local note = RoRBridge.OptionString(optionsB64, "note")
	local fallback = OP_ACTIVITY[tostring(operation or "")] or tostring(operation or "request")
	local line = note
	if line == "" then
		line = fallback
	end
	-- Strip anything that could look like a slash command in chat text.
	line = string.gsub(line, "/", " ")
	if #line > 140 then
		line = string.sub(line, 1, 137) .. "..."
	end
	RoRBridge.ChatPrint("MCP: " .. line)
end

function RoRBridge.HandleRequest(requestId, op, scriptRef, optionsB64)
	local id = tostring(requestId or "")
	local operation = tostring(op or "")
	if id == "" then
		return
	end
	if RoRBridge._processedRequests[id] or RoRBridge._inflight[id] then
		RoRBridge.Debug("HandleRequest skip id=" .. id .. " (already processed/inflight)")
		return
	end
	RoRBridge._processedRequests[id] = true
	RoRBridge._lastRequestId = id
	RoRBridge.Debug("HandleRequest id=" .. id .. " op=" .. operation .. " scriptRef=" .. tostring(scriptRef or ""))
	RoRBridge.AnnounceRequest(operation, optionsB64)

	if operation == "bridge.ping" then
		RoRBridge.Debug("HandleRequest: bridge.ping")
		RoRBridge.Complete(id, true, {
			pong = true,
			enabled = RoRBridge._enabled,
			sessionId = RoRBridge._sessionId,
			protocolVersion = RoRBridge.settings.protocolVersion,
		})
		return
	end

	if operation == "bags.dump" then
		RoRBridge.Debug("HandleRequest: bags.dump")
		local data, err = RoRBridge.DumpBags(80)
		if err then
			RoRBridge.Complete(id, false, nil, err)
		else
			RoRBridge.Complete(id, true, data)
		end
		return
	end

	if operation == "sp3.probe" then
		RoRBridge.Debug("HandleRequest: sp3.probe")
		local data, err = RoRBridge.DumpTestProbe()
		if err then
			RoRBridge.Complete(id, false, nil, err)
		else
			RoRBridge.Complete(id, true, data)
		end
		return
	end

	if operation == "sp3.snapshot" or operation == "sp3.force_build" then
		RoRBridge.Debug("HandleRequest: " .. operation)
		local data, err = RoRBridge.DumpStockPiler3Snapshot({
			forceBuild = (operation == "sp3.force_build"),
		})
		if err then
			RoRBridge.Complete(id, false, nil, err)
		else
			RoRBridge.Complete(id, true, data)
		end
		return
	end

	if operation == "chat.send" then
		-- Plain SendChatText from OnUpdate — no /script trampoline, no /say in the text.
		local text = tostring(RoRBridge.LoadChunkedPayload(
			string.gsub(tostring(scriptRef or ""), "^logs[/\\]", "")
		) or "")
		RoRBridge.Debug("HandleRequest: chat.send chars=" .. tostring(#text))
		if text == "" then
			RoRBridge.Complete(id, false, nil, "EMPTY_CHAT_TEXT")
			return
		end
		if not SendChatText then
			RoRBridge.Complete(id, false, nil, "SENDCHATTEXT_MISSING")
			return
		end
		local okSend, sendErr = pcall(SendChatText, toWide(text), L"")
		if not okSend then
			RoRBridge.Complete(id, false, nil, "SEND_ERROR:" .. tostring(sendErr))
			return
		end
		RoRBridge.Complete(id, true, { sent = true, text = text })
		return
	end

	if operation ~= "script.run" then
		RoRBridge.Debug("HandleRequest: unknown op " .. operation)
		RoRBridge.Complete(id, false, nil, "UNKNOWN_OPERATION:" .. operation)
		return
	end

	local scriptName = tostring(scriptRef or "")
	-- Accept bare filename or logs/ prefix.
	scriptName = string.gsub(scriptName, "^logs[/\\]", "")
	local code = RoRBridge.LoadChunkedPayload(scriptName)
	if code == nil then
		RoRBridge.Debug("HandleRequest: script payload missing " .. scriptName)
		RoRBridge.Complete(id, false, nil, "SCRIPT_PAYLOAD_MISSING:" .. scriptName)
		return
	end
	RoRBridge.ExecuteScript(id, code)
end

function RoRBridge.PollRequests()
	if not RoRBridge._enabled then
		return
	end
	if not BuildTableFromCSV then
		RoRBridge.Debug("PollRequests: BuildTableFromCSV missing")
		return
	end
	RoRBridge.RequestRows = {}
	local okLoad, loadResult = pcall(BuildTableFromCSV, RoRBridge.settings.requestCsvPath, "RoRBridge.RequestRows")
	if not okLoad or loadResult == false then
		RoRBridge.Debug("PollRequests: CSV load failed ok=" .. tostring(okLoad) .. " result=" .. tostring(loadResult))
		return
	end
	local pending = 0
	for _, row in pairs(RoRBridge.RequestRows or {}) do
		local requestId = tostring(row.RequestId or row.requestId or row[2] or "")
		local op = tostring(row.Op or row.op or row[3] or "")
		local status = tostring(row.Status or row.status or row[4] or "")
		local scriptRef = tostring(row.ScriptRef or row.scriptRef or row[5] or "")
		local optionsB64 = tostring(row.OptionsB64 or row.optionsB64 or row[6] or "")
		if requestId ~= "" and requestId ~= "RequestId" and string.upper(status) == "PENDING" then
			pending = pending + 1
			RoRBridge.HandleRequest(requestId, op, scriptRef, optionsB64)
		end
	end
	if pending > 0 then
		RoRBridge.Debug("PollRequests: handled pending=" .. tostring(pending))
	end
end

function RoRBridge.OnSlash(input)
	local words = splitWords(input)
	local command = string.lower(tostring(words[1] or "help"))
	RoRBridge.Debug("OnSlash: " .. tostring(input or ""))
	if command == "on" then
		RoRBridge.SetEnabled(true)
		return
	end
	if command == "off" then
		RoRBridge.SetEnabled(false)
		return
	end
	if command == "status" then
		RoRBridge.ChatPrint(
			"enabled="
				.. tostring(RoRBridge._enabled)
				.. " debug="
				.. tostring(RoRBridge.settings.printDebug)
				.. " session="
				.. tostring(RoRBridge._sessionId)
				.. " lastRequest="
				.. tostring(RoRBridge._lastRequestId)
				.. " protocol="
				.. tostring(RoRBridge.settings.protocolVersion),
			true
		)
		return
	end
	if command == "debug" then
		local toggle = parseToggleWord(words[2])
		if toggle == nil then
			RoRBridge.SetDebugEnabled(not RoRBridge.settings.printDebug)
		else
			RoRBridge.SetDebugEnabled(toggle)
		end
		return
	end
	if command == "messages" then
		local toggle = parseToggleWord(words[2])
		RoRBridgeSaved = RoRBridgeSaved or {}
		if toggle == nil then
			RoRBridgeSaved.printStatusToChat = not RoRBridge.settings.printStatusToChat
		else
			RoRBridgeSaved.printStatusToChat = toggle
		end
		RoRBridge.settings.printStatusToChat = RoRBridgeSaved.printStatusToChat and true or false
		RoRBridge.ChatPrint(
			RoRBridge.settings.printStatusToChat and "Status messages on." or "Status messages off.",
			true
		)
		return
	end
	RoRBridge.ChatPrint("Commands: /rormcp on|off|status|debug|messages|help", true)
end

function RoRBridge.RegisterSlash()
	if LibSlash and LibSlash.RegisterSlashCmd then
		LibSlash.RegisterSlashCmd("rormcp", function(input)
			RoRBridge.OnSlash(input)
		end)
		LibSlash.RegisterSlashCmd("rorbridge", function(input)
			RoRBridge.OnSlash(input)
		end)
		RoRBridge.Debug("RegisterSlash: LibSlash ok")
	else
		RoRBridge.Debug("RegisterSlash: LibSlash missing")
	end
end

function RoRBridge.OnInitialize()
	RoRBridge.ApplySavedSettings()
	RoRBridge._sessionId = "s" .. tostring(math.floor(nowSeconds() * 1000) % 100000000)
	RoRBridge._startedUtc = nowUtcText()
	RoRBridge._wallMs = 0
	RoRBridge._wallAnchor = nil
	RoRBridge._startupCsvDelayLeft = tonumber(RoRBridge.settings.startupCsvDelaySeconds) or 2.0
	RoRBridge.Debug(
		"OnInitialize session="
			.. tostring(RoRBridge._sessionId)
			.. " enabled="
			.. tostring(RoRBridge._enabled)
			.. " debug="
			.. tostring(RoRBridge.settings.printDebug)
	)
	RoRBridge.RegisterSlash()
	RoRBridge.EnsureResultLog()
	RoRBridge.EnsureStatusLog()
	RoRBridge.WriteHeartbeat(true)
	RoRBridge.ChatPrint(
		"Loaded. Use /rormcp on to accept MCP script requests (disabled by default).",
		true
	)
end

function RoRBridge.OnShutdown()
	RoRBridge.Debug("OnShutdown")
	RoRBridge.FlushDirtyLogs()
end

function RoRBridge.OnUpdate(timePassed)
	local dt = tonumber(timePassed) or 0
	if dt < 0 then
		dt = 0
	end
	RoRBridge._wallMs = (RoRBridge._wallMs or 0) + dt * 1000

	if RoRBridge._startupCsvDelayLeft ~= nil then
		RoRBridge._startupCsvDelayLeft = RoRBridge._startupCsvDelayLeft - dt
		if RoRBridge._startupCsvDelayLeft > 0 then
			return
		end
		RoRBridge._startupCsvDelayLeft = nil
		RoRBridge.Debug("OnUpdate: startup CSV delay elapsed; first poll")
		RoRBridge.FlushDirtyLogs()
		RoRBridge.WriteHeartbeat(true)
		RoRBridge.PollRequests()
		return
	end

	RoRBridge._elapsed = RoRBridge._elapsed + dt
	RoRBridge._heartbeatElapsed = (RoRBridge._heartbeatElapsed or 0) + dt
	if RoRBridge._elapsed < (RoRBridge.settings.pollIntervalSeconds or 0.5) then
		return
	end
	RoRBridge._elapsed = 0
	RoRBridge.FlushDirtyLogs()
	local heartbeatEvery = tonumber(RoRBridge.settings.heartbeatIntervalSeconds) or 2.0
	if RoRBridge._heartbeatElapsed >= heartbeatEvery then
		RoRBridge._heartbeatElapsed = 0
		RoRBridge.WriteHeartbeat(false)
	end
	RoRBridge.PollRequests()
end
