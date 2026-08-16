-- ProPresenter Playlist for grandMA3 (target: v2.3.2)
-- Displays the active ProPresenter playlist in an overlay window and keeps it
-- updated by polling the ProPresenter openapi (v1) over LuaSocket.
--
-- Architecture (see docs/design.md):
--   Json  - bundled pure-Lua JSON decoder (deterministic across platforms)
--   Http  - non-blocking HTTP GET over LuaSocket; yields while waiting so the
--           console UI thread is never stalled, even with ProPresenter offline
--   Model - pure functions turning API JSON into row/table state
--   Cues  - pure playlist -> phantom-sequence cue model (live sync)
--   Ui    - overlay window built from the MA3 UI object model
--   App   - polling state machine tying it all together
--
-- Json/Http.parseResponse/Model/Cues are pure and are exercised by the
-- off-console test suite (tests/unit_tests.lua) under desktop Lua 5.4.

local pluginName, componentName, signalTable, my_handle = select(1, ...)

local DEFAULTS = {
    host = "192.168.0.210",
    port = 1025,
    pollInterval = 0.5,   -- seconds between polls when healthy
    offlineInterval = 5,  -- seconds between reconnect attempts when offline
    requestTimeout = 2,   -- overall deadline per HTTP request
}

local VAR_HOST = "PPMA3HOST"
local VAR_PORT = "PPMA3PORT"
local VAR_VALIDATED = "PPMA3OK" -- "1" once the saved target has connected
local VAR_CONTROL = "PPMA3CONTROL" -- "1" = control enabled; default monitor-only (FR-30)

-- Reserved macro pool slots for the live-sync control surface (FR-42;
-- confirm against the production show file). Created by
-- Plugin "PPControl" "install"; the toggle macro doubles as the
-- control-mode indicator (PQ-04). The reserved sequence slot is Seq.POOL.
local MACRO_BASE = 9001
local MACRO_TOGGLE = MACRO_BASE + 5

-- =========================================================================
-- Json: minimal strict JSON decoder (objects, arrays, strings with escapes,
-- numbers, true/false/null). null decodes to Json.null sentinel.
-- =========================================================================
local Json = {}
Json.null = setmetatable({}, { __tostring = function() return "null" end })

do
    local function decodeError(str, pos, msg)
        error(string.format("JSON error at %d: %s", pos, msg), 0)
    end

    local function skipWhitespace(str, pos)
        local _, e = str:find("^[ \t\r\n]*", pos)
        return e + 1
    end

    local parseValue

    local escapeMap = {
        ['"'] = '"', ["\\"] = "\\", ["/"] = "/", b = "\b",
        f = "\f", n = "\n", r = "\r", t = "\t",
    }

    local function parseString(str, pos)
        local out, i = {}, pos + 1
        while true do
            local c = str:sub(i, i)
            if c == "" then
                decodeError(str, i, "unterminated string")
            elseif c == '"' then
                return table.concat(out), i + 1
            elseif c == "\\" then
                local esc = str:sub(i + 1, i + 1)
                if esc == "u" then
                    local hex = str:sub(i + 2, i + 5)
                    if not hex:match("^%x%x%x%x$") then
                        decodeError(str, i, "bad unicode escape")
                    end
                    out[#out + 1] = utf8.char(tonumber(hex, 16))
                    i = i + 6
                elseif escapeMap[esc] then
                    out[#out + 1] = escapeMap[esc]
                    i = i + 2
                else
                    decodeError(str, i, "bad escape '\\" .. esc .. "'")
                end
            else
                out[#out + 1] = c
                i = i + 1
            end
        end
    end

    local function parseNumber(str, pos)
        local numStr = str:match("^-?%d+%.?%d*[eE]?[+%-]?%d*", pos)
        local n = tonumber(numStr)
        if not n then
            decodeError(str, pos, "bad number")
        end
        return n, pos + #numStr
    end

    local function parseArray(str, pos)
        local arr, i = {}, skipWhitespace(str, pos + 1)
        if str:sub(i, i) == "]" then
            return arr, i + 1
        end
        while true do
            local v
            v, i = parseValue(str, i)
            arr[#arr + 1] = v
            i = skipWhitespace(str, i)
            local c = str:sub(i, i)
            if c == "]" then
                return arr, i + 1
            elseif c == "," then
                i = skipWhitespace(str, i + 1)
            else
                decodeError(str, i, "expected ',' or ']'")
            end
        end
    end

    local function parseObject(str, pos)
        local obj, i = {}, skipWhitespace(str, pos + 1)
        if str:sub(i, i) == "}" then
            return obj, i + 1
        end
        while true do
            if str:sub(i, i) ~= '"' then
                decodeError(str, i, "expected object key")
            end
            local key, v
            key, i = parseString(str, i)
            i = skipWhitespace(str, i)
            if str:sub(i, i) ~= ":" then
                decodeError(str, i, "expected ':'")
            end
            i = skipWhitespace(str, i + 1)
            v, i = parseValue(str, i)
            obj[key] = v
            i = skipWhitespace(str, i)
            local c = str:sub(i, i)
            if c == "}" then
                return obj, i + 1
            elseif c == "," then
                i = skipWhitespace(str, i + 1)
            else
                decodeError(str, i, "expected ',' or '}'")
            end
        end
    end

    parseValue = function(str, pos)
        local c = str:sub(pos, pos)
        if c == "{" then
            return parseObject(str, pos)
        elseif c == "[" then
            return parseArray(str, pos)
        elseif c == '"' then
            return parseString(str, pos)
        elseif c == "t" and str:sub(pos, pos + 3) == "true" then
            return true, pos + 4
        elseif c == "f" and str:sub(pos, pos + 4) == "false" then
            return false, pos + 5
        elseif c == "n" and str:sub(pos, pos + 3) == "null" then
            return Json.null, pos + 4
        elseif c:match("[%-%d]") then
            return parseNumber(str, pos)
        end
        decodeError(str, pos, "unexpected character '" .. c .. "'")
    end

    -- Returns value or nil, errorMessage
    function Json.decode(str)
        local ok, result = pcall(function()
            local v, pos = parseValue(str, skipWhitespace(str, 1))
            pos = skipWhitespace(str, pos)
            if pos <= #str then
                decodeError(str, pos, "trailing garbage")
            end
            return v
        end)
        if ok then
            return result
        end
        return nil, result
    end

    function Json.isNull(v)
        return v == nil or v == Json.null
    end
end

-- =========================================================================
-- Http: non-blocking GET over LuaSocket. All waiting is done in short
-- coroutine.yield slices; an overall deadline bounds every request.
-- =========================================================================
local Http = {}

do
    -- Parses a complete HTTP/1.1 response (we request Connection: close and
    -- read until the server closes). Handles Content-Length and chunked
    -- transfer encoding. Returns statusCode, body or nil, errorMessage.
    function Http.parseResponse(raw)
        local statusLine, rest = raw:match("^(.-)\r\n(.*)$")
        if not statusLine then
            return nil, "malformed response (no status line)"
        end
        local status = tonumber(statusLine:match("^HTTP/%d%.%d (%d%d%d)"))
        if not status then
            return nil, "malformed status line: " .. statusLine
        end
        local headerBlock, body = rest:match("^(.-)\r\n\r\n(.*)$")
        if not headerBlock then
            -- No blank line: headers only, empty body
            headerBlock, body = rest, ""
        end
        local headers = {}
        for line in headerBlock:gmatch("[^\r\n]+") do
            local k, v = line:match("^([^:]+):%s*(.*)$")
            if k then
                headers[k:lower()] = v
            end
        end
        if (headers["transfer-encoding"] or ""):lower():find("chunked") then
            local decoded, pos = {}, 1
            while true do
                local sizeHex, nextPos = body:match("^(%x+)[^\r\n]*\r\n()", pos)
                if not sizeHex then
                    return nil, "malformed chunked body"
                end
                local size = tonumber(sizeHex, 16)
                if size == 0 then
                    break
                end
                decoded[#decoded + 1] = body:sub(nextPos, nextPos + size - 1)
                pos = nextPos + size + 2 -- skip chunk data + CRLF
            end
            body = table.concat(decoded)
        elseif headers["content-length"] then
            local len = tonumber(headers["content-length"])
            if len and #body >= len then
                body = body:sub(1, len)
            end
        end
        return status, body, headers
    end

    -- Non-blocking GET. Yields while waiting; never blocks the UI thread.
    -- Returns statusCode, body or nil, errorMessage.
    function Http.get(socketLib, host, port, path, timeout)
        timeout = timeout or DEFAULTS.requestTimeout
        local deadline = socketLib.gettime() + timeout
        local tcp = socketLib.tcp()
        tcp:settimeout(0)

        local function fail(msg)
            tcp:close()
            return nil, msg
        end

        -- Non-blocking connect, portable across platforms: in-progress error
        -- strings differ (macOS "Operation already in progress", Windows
        -- "Invalid argument" from WSAEINVAL), so only an explicit refusal
        -- fails fast; anything else waits on select() bounded by the
        -- deadline, with connect() re-called to detect establishment.
        while true do
            local ok, cerr = tcp:connect(host, port)
            if ok or cerr == "already connected" then
                break
            end
            if cerr and cerr:lower():find("refused") then
                return fail("connection refused")
            end
            local _, writable = socketLib.select(nil, { tcp }, 0)
            if writable and #writable > 0 then
                break
            end
            if socketLib.gettime() > deadline then
                return fail("connect timeout")
            end
            coroutine.yield(0.02)
        end

        local request = string.format(
            "GET %s HTTP/1.1\r\nHost: %s:%d\r\nAccept: application/json\r\nConnection: close\r\n\r\n",
            path, host, port)
        local sent = 1
        while sent <= #request do
            local i, err, lastByte = tcp:send(request, sent)
            if i then
                sent = i + 1
            elseif err == "timeout" then
                sent = lastByte + 1
                coroutine.yield(0.02)
            else
                return fail("send failed: " .. tostring(err))
            end
            if socketLib.gettime() > deadline then
                return fail("send timeout")
            end
        end

        local buffer = {}
        while true do
            local data, err, partial = tcp:receive(8192)
            if data then
                buffer[#buffer + 1] = data
            elseif partial and #partial > 0 then
                buffer[#buffer + 1] = partial
            end
            if err == "closed" then
                break
            elseif err == "timeout" then
                if socketLib.gettime() > deadline then
                    return fail("response timeout")
                end
                coroutine.yield(0.02)
            elseif err and err ~= "closed" then
                return fail("receive failed: " .. tostring(err))
            end
        end
        tcp:close()

        local raw = table.concat(buffer)
        if #raw == 0 then
            return nil, "empty reply"
        end
        return Http.parseResponse(raw)
    end

    -- ---- Streaming (live sync): ProPresenter status endpoints accept
    -- ?chunked=true and then push one complete JSON object per change as one
    -- HTTP chunk (verified against 21.3, see docs/design.md PQ-07). The
    -- highlight driver reads that stream for push latency instead of polling.

    -- Incremental chunked-response parser. Pure: feed it bytes as they
    -- arrive, get back the list of complete chunk bodies. Survives feeds
    -- split at any byte boundary.
    function Http.streamParserNew()
        return { buf = "", phase = "status" }
    end

    -- -> bodies[] or nil, error. A returned error is fatal for the stream.
    function Http.streamParserFeed(p, data)
        p.buf = p.buf .. data
        if p.phase == "status" then
            local headerEnd = p.buf:find("\r\n\r\n", 1, true)
            if not headerEnd then
                return {}
            end
            local head = p.buf:sub(1, headerEnd - 1)
            p.buf = p.buf:sub(headerEnd + 4)
            local status = tonumber(head:match("^HTTP/%d%.%d (%d%d%d)"))
            if status ~= 200 then
                return nil, "HTTP " .. tostring(status)
            end
            if not head:lower():find("transfer%-encoding:%s*chunked") then
                return nil, "not a chunked stream"
            end
            p.phase = "chunks"
        end
        local bodies = {}
        while true do
            local sizeHex, dataStart = p.buf:match("^(%x+)[^\r\n]*\r\n()")
            if not sizeHex then
                -- No complete size line yet. If a line terminator is already
                -- present, what precedes it was not a chunk size: corrupt.
                if p.buf:find("\r\n", 1, true) then
                    return nil, "malformed chunk framing"
                end
                return bodies
            end
            local size = tonumber(sizeHex, 16)
            if size == 0 then
                return nil, "stream ended by server"
            end
            if #p.buf < dataStart + size + 1 then -- data + trailing CRLF
                return bodies
            end
            bodies[#bodies + 1] = p.buf:sub(dataStart, dataStart + size - 1)
            p.buf = p.buf:sub(dataStart + size + 2)
        end
    end

    -- Non-blocking stream connection. Unlike Http.get this never yields:
    -- streamTick does whatever the socket allows right now and returns, so
    -- the poll loop can call it every tick alongside its other work.
    function Http.streamOpen(socketLib, host, port, path, connectTimeout)
        local tcp = socketLib.tcp()
        tcp:settimeout(0)
        return {
            socketLib = socketLib,
            tcp = tcp,
            host = host,
            port = port,
            phase = "connecting",
            request = string.format(
                "GET %s HTTP/1.1\r\nHost: %s:%d\r\nAccept: application/json\r\n\r\n",
                path, host, port),
            sent = 0,
            parser = Http.streamParserNew(),
            openDeadline = socketLib.gettime()
                + (connectTimeout or DEFAULTS.requestTimeout),
            lastDataAt = nil,
        }
    end

    -- -> bodies[] (possibly empty) or nil, error. An error means the stream
    -- is dead; close it and either reopen or fall back to polling.
    function Http.streamTick(stream)
        local tcp = stream.tcp
        if stream.phase == "connecting" then
            local ok, cerr = tcp:connect(stream.host, stream.port)
            if ok or cerr == "already connected" then
                stream.phase = "sending"
            elseif cerr and cerr:lower():find("refused") then
                return nil, "connection refused"
            else
                local _, writable = stream.socketLib.select(nil, { tcp }, 0)
                if writable and #writable > 0 then
                    stream.phase = "sending"
                elseif stream.socketLib.gettime() > stream.openDeadline then
                    return nil, "connect timeout"
                else
                    return {}
                end
            end
        end
        if stream.phase == "sending" then
            while stream.sent < #stream.request do
                local i, err, lastByte = tcp:send(stream.request, stream.sent + 1)
                if i then
                    stream.sent = i
                elseif err == "timeout" then
                    stream.sent = lastByte
                    if stream.socketLib.gettime() > stream.openDeadline then
                        return nil, "send timeout"
                    end
                    return {}
                else
                    return nil, "send failed: " .. tostring(err)
                end
            end
            stream.phase = "reading"
        end
        local bodies = {}
        while true do
            local data, err, partial = tcp:receive(8192)
            local got = data or (partial and #partial > 0 and partial)
            if got then
                stream.lastDataAt = stream.socketLib.gettime()
                local out, perr = Http.streamParserFeed(stream.parser, got)
                if not out then
                    return nil, perr
                end
                for _, body in ipairs(out) do
                    bodies[#bodies + 1] = body
                end
            end
            if err == "closed" then
                return nil, "stream closed"
            elseif not data then
                return bodies -- nothing more available right now
            end
        end
    end

    function Http.streamClose(stream)
        if stream and stream.tcp then
            pcall(function() stream.tcp:close() end)
        end
    end
end

-- =========================================================================
-- Model: pure transformations from decoded API JSON to display state.
-- =========================================================================
local Model = {}

do
    -- Parses a playlist pointer from either /v1/playlist/active (data nested
    -- under .presentation) or /v1/playlist/focused (data at top level).
    -- -> { playlistUuid, playlistName, itemUuid } or nil
    function Model.parsePlaylistPointer(decoded)
        local node = decoded and decoded.presentation or decoded
        if not node or Json.isNull(node) or Json.isNull(node.playlist) then
            return nil
        end
        local result = {
            playlistUuid = node.playlist.uuid,
            playlistName = node.playlist.name,
        }
        if node.item ~= nil and not Json.isNull(node.item) then
            result.itemUuid = node.item.uuid
        end
        return result
    end

    -- /v1/playlist/{uuid} -> array of rows:
    --   { kind = "presentation"|"header"|"other", name, itemUuid,
    --     presUuid|nil, arrUuid|nil, countKey|nil }
    -- countKey identifies the slide-count cache entry: two playlist items may
    -- use the same presentation with different arrangements.
    function Model.buildRows(decoded)
        local rows = {}
        for _, item in ipairs((decoded and decoded.items) or {}) do
            local kind = item.type
            if kind ~= "presentation" and kind ~= "header" then
                kind = "other" -- placeholders, media, etc: shown, no slide data
            end
            local presUuid, arrUuid = nil, nil
            local info = item.presentation_info
            if info and not Json.isNull(info) then
                if not Json.isNull(info.presentation_uuid) then
                    presUuid = info.presentation_uuid
                end
                if info.arrangement_uuid ~= nil and
                   not Json.isNull(info.arrangement_uuid) and
                   info.arrangement_uuid ~= "" then
                    arrUuid = info.arrangement_uuid
                end
            end
            local headerColor = nil
            local hc = item.header_color
            if kind == "header" and hc and not Json.isNull(hc) then
                headerColor = {
                    r = tonumber(hc.red) or 0,
                    g = tonumber(hc.green) or 0,
                    b = tonumber(hc.blue) or 0,
                    a = tonumber(hc.alpha) or 1,
                }
            end
            rows[#rows + 1] = {
                kind = kind,
                name = (item.id and item.id.name) or "?",
                itemUuid = item.id and item.id.uuid,
                presUuid = presUuid,
                arrUuid = arrUuid,
                countKey = presUuid and (presUuid .. "|" .. (arrUuid or "")) or nil,
                headerColor = headerColor,
            }
        end
        return rows
    end

    -- /v1/presentation/{uuid} -> { count, groups, slides }: the
    -- arrangement-expanded slide total, the group name of every slide in play
    -- order, and per-slide details ({ group, label, text }) in the same order.
    -- With an arrangement, groups repeat (Verse, Chorus, Verse...) and both
    -- the count and the sequence follow it, matching how slide_index counts.
    function Model.presentationDetails(decoded, arrangementUuid)
        local pres = decoded and decoded.presentation
        if not pres or Json.isNull(pres) then
            return { count = 0, groups = {}, slides = {} }
        end
        local groupList = (not Json.isNull(pres.groups)) and pres.groups or {}
        local byUuid = {}
        for _, group in ipairs(groupList) do
            if group.uuid ~= nil and not Json.isNull(group.uuid) then
                byUuid[group.uuid] = group
            end
        end
        local sequence = groupList
        if arrangementUuid and not Json.isNull(pres.arrangements) then
            for _, arr in ipairs(pres.arrangements or {}) do
                if arr.id and arr.id.uuid == arrangementUuid then
                    sequence = {}
                    for _, groupUuid in ipairs((not Json.isNull(arr.groups)) and arr.groups or {}) do
                        if byUuid[groupUuid] then
                            sequence[#sequence + 1] = byUuid[groupUuid]
                        end
                    end
                    break
                end
            end
        end
        local details = { count = 0, groups = {}, slides = {} }
        for _, group in ipairs(sequence) do
            local slides = (not Json.isNull(group.slides)) and group.slides or {}
            local name = (group.name ~= nil and not Json.isNull(group.name))
                and group.name or ""
            -- Group color drives the slide cue's foreground in the sequence
            local color = nil
            local gc = group.color
            if gc and not Json.isNull(gc) then
                color = {
                    r = tonumber(gc.red) or 0,
                    g = tonumber(gc.green) or 0,
                    b = tonumber(gc.blue) or 0,
                    a = tonumber(gc.alpha) or 1,
                }
            end
            for _, slide in ipairs(slides) do
                details.count = details.count + 1
                details.groups[details.count] = name
                local label, text = "", ""
                if type(slide) == "table" then
                    if type(slide.label) == "string" then
                        label = slide.label
                    end
                    if type(slide.text) == "string" then
                        text = slide.text
                    end
                end
                details.slides[details.count] =
                    { group = name, label = label, text = text, color = color }
            end
        end
        return details
    end

    -- Kept as a thin wrapper (used by tests and callers that only need N)
    function Model.slideCount(decoded, arrangementUuid)
        return Model.presentationDetails(decoded, arrangementUuid).count
    end

    -- "current group > next group" for the Groups column; "(end)" after the
    -- last slide, empty when the presentation has no named groups. The
    -- separator is injectable so the UI can line-break at the ">".
    function Model.groupText(details, slideIndex1, separator)
        if not details or not slideIndex1 then
            return ""
        end
        local current = details.groups[slideIndex1]
        if current == nil then
            return ""
        end
        local nextGroup = details.groups[slideIndex1 + 1]
        if current == "" and (nextGroup == "" or nextGroup == nil) then
            return ""
        end
        return current .. (separator or " > ") .. (nextGroup or "(end)")
    end

    -- /v1/presentation/slide_index -> { slideIndex (0-based), presUuid, presName } or nil
    function Model.parseSlideIndex(decoded)
        local pi = decoded and decoded.presentation_index
        if not pi or Json.isNull(pi) then
            return nil
        end
        return {
            slideIndex = pi.index,
            presUuid = pi.presentation_id and pi.presentation_id.uuid,
            presName = pi.presentation_id and pi.presentation_id.name,
        }
    end

    -- Cheap fingerprint to detect playlist content changes between polls
    function Model.rowsFingerprint(rows)
        local parts = {}
        for _, row in ipairs(rows) do
            parts[#parts + 1] = tostring(row.itemUuid) .. row.name
        end
        return table.concat(parts, "|")
    end
end

-- =========================================================================
-- Cues: pure playlist -> phantom-sequence cue model (live-sync enhancement).
-- One whole-numbered marker cue per playlist item (presentation headers,
-- ProPresenter header rows, and other items alike), plus one P.S slide cue
-- per arrangement-expanded slide of each presentation item. P is the 1-based
-- playlist item index; S the 1-based expanded slide index. The model carries
-- the bidirectional map shared by the highlight driver and the jump action
-- (live-sync-spec.md section 5.3).
-- =========================================================================
local Cues = {}

do
    Cues.NAME_MAX = 30   -- cue Name budget in the Sequence Sheet
    Cues.NOTE_MAX = 120  -- cue Note budget (Show Notes panel)

    -- Byte-budget truncation that never cuts a UTF-8 codepoint in half
    -- (slide text arrives as UTF-8; MA3 cue fields take UTF-8 strings).
    local function truncate(s, max)
        if #s <= max then
            return s
        end
        local cut = max - 3 -- room for "..."
        local ok, boundary = pcall(utf8.offset, s, 0, cut + 1)
        if ok and type(boundary) == "number" and boundary <= cut + 1 then
            cut = boundary - 1
        end
        return s:sub(1, cut) .. "..."
    end

    local function firstLine(text)
        if type(text) ~= "string" then
            return nil
        end
        local line = text:match("[^\r\n]+")
        line = line and line:match("^%s*(.-)%s*$")
        if line == nil or line == "" then
            return nil
        end
        return line
    end

    -- FR-04 fallback chain: group label -> truncated first text line -> Slide S
    local function slideName(slide, S)
        if slide and slide.group ~= nil and slide.group ~= "" then
            return truncate(slide.group, Cues.NAME_MAX)
        end
        local line = slide and firstLine(slide.text)
        if line then
            return truncate(line, Cues.NAME_MAX)
        end
        return "Slide " .. S
    end

    -- FR-05: fuller slide text (up to two lines) for the Show Notes panel
    local function slideNote(slide)
        if not slide or type(slide.text) ~= "string" then
            return ""
        end
        local lines = {}
        for rawLine in slide.text:gmatch("[^\r\n]+") do
            local line = rawLine:match("^%s*(.-)%s*$")
            if line ~= "" then
                lines[#lines + 1] = line
            end
            if #lines == 2 then
                break
            end
        end
        return truncate(table.concat(lines, " / "), Cues.NOTE_MAX)
    end

    -- FR-03 numbering: two sub-decimal digits normally ("3.01"), three when a
    -- presentation's expanded count exceeds 99. Numbers stay ascending either
    -- way because the scheme is chosen per presentation.
    function Cues.slideNumber(P, S, count)
        local digits = (count and count > 99) and 3 or 2
        return string.format("%d.%0" .. digits .. "d", P, S)
    end

    -- rows: Model.buildRows output. detailsByKey: countKey ->
    -- Model.presentationDetails (the App's session cache). Returns:
    --   cues     ordered list: { num, kind = "marker"|"slide", itemKind,
    --            name, note, P, S, itemUuid, presUuid }
    --   byNum    cue number string -> cue (reverse map, jump target lookup)
    --   byItem   playlist item uuid -> P
    --   byPres   presentation uuid -> first P using it
    --   countByP P -> expanded slide count
    --   presPs   ascending list of P values that have slide cues (transport)
    --   complete false when some presentation's details were not yet cached;
    --            the caller should rebuild again once the count queue drains
    function Cues.build(rows, detailsByKey)
        local model = { cues = {}, byNum = {}, byItem = {}, byPres = {},
                        countByP = {}, presPs = {}, complete = true }
        for P, row in ipairs(rows) do
            local marker = {
                num = tostring(P), P = P, kind = "marker", itemKind = row.kind,
                name = row.name, note = "",
                itemUuid = row.itemUuid, presUuid = row.presUuid,
                -- ProPresenter header rows carry a color -> row background
                bgColor = row.headerColor,
            }
            model.cues[#model.cues + 1] = marker
            model.byNum[marker.num] = marker
            if row.itemUuid then
                model.byItem[row.itemUuid] = P
            end
            if row.kind == "presentation" then
                if row.presUuid and not model.byPres[row.presUuid] then
                    model.byPres[row.presUuid] = P
                end
                local details = row.countKey and detailsByKey[row.countKey]
                if not details then
                    model.complete = false
                else
                    model.countByP[P] = details.count
                    if details.count > 0 then
                        model.presPs[#model.presPs + 1] = P
                    end
                    for S = 1, details.count do
                        local slide = details.slides and details.slides[S]
                        local cue = {
                            num = Cues.slideNumber(P, S, details.count),
                            P = P, S = S, kind = "slide",
                            itemKind = "presentation",
                            name = slideName(slide, S),
                            note = slideNote(slide),
                            itemUuid = row.itemUuid, presUuid = row.presUuid,
                            -- slide's group color -> cue foreground
                            fgColor = slide and slide.color,
                        }
                        model.cues[#model.cues + 1] = cue
                        model.byNum[cue.num] = cue
                    end
                end
            end
        end
        return model
    end

    -- ProPresenter status -> cue number to highlight (FR-07/FR-10). Prefers
    -- the reported active playlist item (two items may share a presentation);
    -- falls back to the first row using the live presentation. Returns the
    -- item's marker cue when the slide index is unknown or out of range.
    function Cues.cueForStatus(model, itemUuid, presUuid, slideIndex1)
        local P = (itemUuid and model.byItem[itemUuid])
            or (presUuid and model.byPres[presUuid])
        if not P then
            return nil
        end
        local count = model.countByP[P]
        if not slideIndex1 or not count
           or slideIndex1 < 1 or slideIndex1 > count then
            return tostring(P)
        end
        return Cues.slideNumber(P, slideIndex1, count)
    end

    -- FR-35 fingerprint: playlist UUID + ordered presentation identities
    -- (presentation+arrangement) + expanded slide counts. Header/other-item
    -- edits deliberately do NOT change it (manual rebuild covers those).
    -- Unknown counts fingerprint as "?" — callers should treat a fingerprint
    -- taken while counts are still loading as provisional.
    function Cues.fingerprint(playlistUuid, rows, detailsByKey)
        local parts = { tostring(playlistUuid) }
        for _, row in ipairs(rows) do
            if row.kind == "presentation" then
                local details = row.countKey and detailsByKey[row.countKey]
                parts[#parts + 1] = tostring(row.countKey) .. ":"
                    .. (details and tostring(details.count) or "?")
            end
        end
        return table.concat(parts, "|")
    end
end

-- =========================================================================
-- Dispatch: pure decision layer for the PPControl actions (live sync).
-- Maps an action string to either an outbound ProPresenter trigger call or
-- feedback, honoring the monitor/control gate (FR-20/21/24, FR-32).
-- Endpoint choices per docs/design.md PQ-07 findings.
-- =========================================================================
local Dispatch = {}

do
    -- Actions that drive ProPresenter (suppressed in monitor-only mode).
    -- rebuild/toggle_control are console-local and always allowed.
    local OUTBOUND = {
        next_slide = true, prev_slide = true,
        next_pres = true, prev_pres = true,
        ["goto"] = true,
    }

    -- Next/previous P (with slide cues) relative to the current P; header
    -- and zero-slide items are never in presPs, so they are skipped by
    -- construction (FR-21/FR-24). Nil current: enter the list from the
    -- matching end. Nil result: boundary (caller no-ops, FR-21 default).
    local function adjacentPres(model, P, dir)
        local list = model.presPs
        if #list == 0 then
            return nil
        end
        if not P then
            return dir > 0 and list[1] or list[#list]
        end
        if dir > 0 then
            for _, p in ipairs(list) do
                if p > P then
                    return p
                end
            end
        else
            for i = #list, 1, -1 do
                if list[i] < P then
                    return list[i]
                end
            end
        end
        return nil
    end

    -- Relative slide step across the whole service: within the current
    -- presentation when possible, crossing into the adjacent presentation's
    -- first/last slide at its edge (matches ProPresenter's own arrow
    -- behavior). nil = boundary of the service. S may be nil (highlight on
    -- a marker cue): stepping forward enters the presentation at slide 1.
    local function slideStep(model, P, S, dir)
        local count = model.countByP[P] or 0
        if dir > 0 then
            local cand = (S or 0) + 1
            if cand <= count then
                return P, cand
            end
            local nextP = adjacentPres(model, P, 1)
            if nextP then
                return nextP, 1
            end
        else
            local cand = (S or 1) - 1
            if cand >= 1 then
                return P, cand
            end
            local prevP = adjacentPres(model, P, -1)
            if prevP then
                return prevP, model.countByP[prevP]
            end
        end
        return nil
    end

    -- The jump call for playlist item P (optionally a specific slide).
    -- Playlist-item form keeps the playlist context / active item in
    -- ProPresenter; direct presentation form is the fallback when the
    -- playlist uuid is unknown. slideIndex1 defaults to the first slide.
    local function jumpPlan(model, playlistUuid, P, slideIndex1)
        local cue = model.byNum[tostring(P)]
        if slideIndex1 and slideIndex1 > 1 and cue and cue.presUuid then
            return { kind = "http", path = string.format(
                "/v1/presentation/%s/%d/trigger", cue.presUuid, slideIndex1 - 1) }
        end
        if playlistUuid then
            return { kind = "http", path = string.format(
                "/v1/playlist/%s/%d/trigger", playlistUuid, P - 1) }
        end
        if cue and cue.presUuid then
            return { kind = "http", path = string.format(
                "/v1/presentation/%s/0/trigger", cue.presUuid) }
        end
        return { kind = "noop", feedback = "no jump target for item " .. tostring(P) }
    end

    -- ctx = { model, playlistUuid, currentP, currentS, controlEnabled }
    -- -> { kind = "http", path }        issue the ProPresenter call
    --    { kind = "blocked", feedback } monitor-only suppression (FR-32)
    --    { kind = "noop", feedback }    legal but nothing to do (boundaries)
    --    { kind = "rebuild" | "toggle" }console-local actions
    --    { kind = "unknown", feedback }
    function Dispatch.plan(ctx, action, value)
        if action == "rebuild" then
            return { kind = "rebuild" }
        elseif action == "toggle_control" then
            return { kind = "toggle" }
        elseif action == "stop" then
            return { kind = "stop" }
        elseif action == "install" then
            return { kind = "install" }
        end
        if not OUTBOUND[action] then
            return { kind = "unknown",
                     feedback = "unknown action: " .. tostring(action) }
        end
        if not ctx.controlEnabled then
            return { kind = "blocked",
                     feedback = "control disabled (monitor-only)" }
        end

        if action == "next_slide" or action == "prev_slide" then
            local dir = (action == "next_slide") and 1 or -1
            if not ctx.currentP then
                -- Position unknown: best-effort native transport. (The
                -- computed path is preferred - ProPresenter 404s these
                -- endpoints when it cannot step from its current state.)
                return { kind = "http", path = (dir > 0)
                    and "/v1/presentation/active/next/trigger"
                    or "/v1/presentation/active/previous/trigger" }
            end
            local P, S = slideStep(ctx.model, ctx.currentP, ctx.currentS, dir)
            if not P then
                return { kind = "noop", feedback = (dir > 0)
                    and "already at the last slide of the service"
                    or "already at the first slide of the service" }
            end
            return jumpPlan(ctx.model, ctx.playlistUuid, P, S)
        elseif action == "next_pres" or action == "prev_pres" then
            local dir = (action == "next_pres") and 1 or -1
            local target = adjacentPres(ctx.model, ctx.currentP, dir)
            if not target then
                return { kind = "noop", feedback = (dir > 0)
                    and "already at the last presentation"
                    or "already at the first presentation" }
            end
            return jumpPlan(ctx.model, ctx.playlistUuid, target)
        end

        -- goto,{cue number}: slide cues jump to that slide; a presentation's
        -- marker cue jumps to its first slide; other markers are
        -- non-actionable (FR-24).
        local cue = value and ctx.model.byNum[value]
        if not cue then
            return { kind = "noop",
                     feedback = "no such cue: " .. tostring(value) }
        end
        if cue.kind == "slide" then
            return jumpPlan(ctx.model, ctx.playlistUuid, cue.P, cue.S)
        end
        if cue.itemKind == "presentation"
           and (ctx.model.countByP[cue.P] or 0) > 0 then
            return jumpPlan(ctx.model, ctx.playlistUuid, cue.P, 1)
        end
        return { kind = "noop", feedback = "not a slide: " .. tostring(value) }
    end
end

-- =========================================================================
-- Seq: materializes a Cues model into the reserved grandMA3 sequence and
-- drives the native active-cue highlight (live sync). All console commands
-- go through an injected exec function (Cmd on the console, a capture in
-- tests). Syntax verified by the live-sync probe (docs/design.md):
-- Store/Label/Set Note work; cues carry NO Command (PQ-01 corollary); the
-- highlight drives the sequence directly - no executor needed (PQ-02).
-- =========================================================================
local Seq = {}

do
    -- Reserved pool slots (FR-42). Confirm against the production show file
    -- before first import; documented in the README.
    Seq.POOL = 9001            -- Sequence pool
    Seq.APPEARANCE_BASE = 9001 -- Appearance pool (separate pool from Sequence)
    Seq.APPEARANCE_MAX = 9060  -- cap on distinct cue colors per session

    -- MA3 Appearances expose only a background color (BackR/G/B/BackAlpha) -
    -- confirmed on-console: there is no per-appearance foreground/text color
    -- property (ForeR/R/MarkerR/ColorR all had no effect). So both header and
    -- song coloring use the background, alpha-dialed for readability: header
    -- rows opacity is capped (ProPresenter reports them near-opaque, which
    -- washes out the text), and song rows are lighter still so they read
    -- differently from the solid header dividers. Both alphas are tunable;
    -- SONG_ALPHA = nil leaves song rows uncolored.
    Seq.HEADER_ALPHA = 0.6  -- absolute ceiling on header background opacity
    Seq.SONG_ALPHA = 0.35   -- group-color tint kept light for readability
    -- The Sequence Sheet renders cue names in a fixed medium-grey we cannot
    -- recolor per cue (unlike the peek window, which draws its own white
    -- text). Bright header colors (e.g. yellow) then have poor text contrast,
    -- so header opacity is scaled down by color luminance to keep the blended
    -- background dark enough for the grey text; dark headers keep the ceiling.
    Seq.HEADER_LUMA_TARGET = 0.32

    -- MA3 command arguments are double-quoted; embedded double quotes are
    -- replaced (not escaped - the command line has no escape syntax) and
    -- line breaks flattened.
    local function q(s)
        local clean = tostring(s):gsub('"', "'"):gsub("[\r\n]+", " ")
        return '"' .. clean .. '"'
    end

    -- ProPresenter colors are 0..1 floats; MA3 appearance channels are 0..255.
    local function chan(f)
        return math.max(0, math.min(255,
            math.floor((tonumber(f) or 0) * 255 + 0.5)))
    end

    -- Per-session appearance allocator: one Appearance pool object per unique
    -- (kind, color), reused across rebuilds so the show file does not grow
    -- (NFR-03). Held on the App state; created fresh only per engine start.
    function Seq.newAppearances()
        return { byKey = {}, nextSlot = Seq.APPEARANCE_BASE }
    end

    -- Ensures a background Appearance exists for this rgb+alpha and returns
    -- its pool slot (nil = session color budget exhausted). Stores/labels/sets
    -- only on first sight; later cues with the same color reuse the slot
    -- (NFR-03: rebuilds re-assign but never re-store).
    local function ensureAppearance(exec, alloc, r, g, b, a)
        local key = string.format("%d,%d,%d,%d", r, g, b, a)
        local slot = alloc.byKey[key]
        if slot then return slot end
        if alloc.nextSlot > Seq.APPEARANCE_MAX then return nil end
        slot = alloc.nextSlot
        alloc.nextSlot = slot + 1
        alloc.byKey[key] = slot
        exec(string.format("Store Appearance %d /NoConfirm", slot))
        exec(string.format('Label Appearance %d "PPMA3 %s"', slot, key))
        exec(string.format('Set Appearance %d Property "BackR" "%d" '
            .. 'Property "BackG" "%d" Property "BackB" "%d" '
            .. 'Property "BackAlpha" "%d"', slot, r, g, b, a))
        return slot
    end

    -- Applies a cue's color as a row background: header rows at the header
    -- color's alpha, song slide cues at the lighter SONG_ALPHA.
    local function applyColor(exec, alloc, cue)
        local col, alpha
        if cue.bgColor then
            col = cue.bgColor
            -- Scale opacity down for bright colors so the grey cue text stays
            -- readable: keep the blended background at/under the luma target.
            local luma = 0.299 * (col.r or 0) + 0.587 * (col.g or 0)
                + 0.114 * (col.b or 0)
            local readable = Seq.HEADER_LUMA_TARGET / math.max(luma, 0.05)
            alpha = math.min(col.a or 1, Seq.HEADER_ALPHA, readable)
        elseif cue.fgColor and Seq.SONG_ALPHA then
            col = cue.fgColor
            alpha = Seq.SONG_ALPHA
        else
            return
        end
        local slot = ensureAppearance(exec, alloc,
            chan(col.r), chan(col.g), chan(col.b), chan(alpha))
        if slot then
            exec(string.format("Assign Appearance %d At Sequence %d Cue %s",
                slot, Seq.POOL, cue.num))
        end
    end

    -- Rebuilds the reserved sequence from a cue model: delete, then store +
    -- label (+ note) per cue, in order. onStep (optional) is called between
    -- cues so the caller can coroutine.yield - a service-sized playlist
    -- issues hundreds of commands and must not stall the console (NFR-01).
    function Seq.materialize(exec, model, title, onStep, appearances)
        local alloc = appearances or Seq.newAppearances()
        exec(string.format("Delete Sequence %d /NoConfirm", Seq.POOL))
        -- Labeling waits until the first Store has created the sequence.
        local labeled = false
        for _, cue in ipairs(model.cues) do
            exec(string.format("Store Sequence %d Cue %s /NoConfirm",
                Seq.POOL, cue.num))
            if not labeled then
                if title and title ~= "" then
                    exec(string.format("Label Sequence %d %s", Seq.POOL, q(title)))
                end
                labeled = true
            end
            exec(string.format("Label Sequence %d Cue %s %s",
                Seq.POOL, cue.num, q(cue.name)))
            if cue.note and cue.note ~= "" then
                exec(string.format('Set Sequence %d Cue %s Property "Note" %s',
                    Seq.POOL, cue.num, q(cue.note)))
            end
            applyColor(exec, alloc, cue)
            if onStep then
                onStep()
            end
        end
        return #model.cues
    end

    -- Moves the native active-cue indication (FR-10). ProPresenter status
    -- is the single source of truth; callers debounce, this just emits.
    function Seq.highlight(exec, num)
        exec(string.format("Goto Sequence %d Cue %s /NoConfirm", Seq.POOL, num))
    end

    -- Stops the sequence (used when the playlist goes away entirely).
    function Seq.off(exec)
        exec(string.format("Off Sequence %d /NoConfirm", Seq.POOL))
    end
end

-- =========================================================================
-- Ui: overlay window. Only compiled/used inside MA3.
-- =========================================================================
local Ui = {}

do
    -- Columns: active marker | presentation | slide | total | groups
    local COL_SIZES = { "40", nil, "80", "80", "115" } -- nil = stretch
    local COL_TITLES = { "", "Presentation", "Slide", "Total", "Groups" }
    local NUM_COLS = 5
    local ROW_HEIGHT = 44 -- tall enough for the two-line Groups cell
    local TITLE_HEIGHT = 60
    local STATUS_HEIGHT = 28

    -- BackColor must reference a color OBJECT, not an RGB literal. Acquire a
    -- named entry in the theme's Global color group once per unique color
    -- (reusing an existing entry by name) and assign its handle. On any API
    -- mismatch the header row simply stays uncolored.
    -- Active-row highlight: a lighter grey than the window background
    local HIGHLIGHT_GREY = { r = 0.78, g = 0.78, b = 0.78 }
    local HIGHLIGHT_ALPHA = 0x80 -- 50%

    local function themeColor(color, alphaByte)
        local hex = string.format("%02x%02x%02x%02x",
            math.floor(color.r * 255 + 0.5),
            math.floor(color.g * 255 + 0.5),
            math.floor(color.b * 255 + 0.5),
            alphaByte or 0x73) -- default 45% alpha keeps row text readable
        _G.PPMA3_COLORS = _G.PPMA3_COLORS or {}
        local cached = _G.PPMA3_COLORS[hex]
        if cached ~= nil then
            return cached or nil -- false caches a failed attempt
        end
        local ok, handle = pcall(function()
            local group = Root().ColorTheme.ColorGroups.Global
            local name = "PPMA3_" .. hex
            for i = 1, group:Count() do
                local child = group:Ptr(i)
                if child and child.Name == name then
                    return child
                end
            end
            local created = group:Acquire()
            created:Set("name", name)
            created:Set("rgba", hex)
            return created
        end)
        local result = (ok and handle) and handle or false
        _G.PPMA3_COLORS[hex] = result
        return result or nil
    end

    -- Scrolls so the given data row sits near the top of the viewport, with
    -- one row of context above it (same ScrollDo API MA3's own UI code uses).
    local function scrollRowNearTop(ui, dataRow)
        pcall(function()
            local offset = math.max(0, (dataRow - 1) * ROW_HEIGHT)
            ui.scrollBox:ScrollDo(Enums.ScrollType.Vertical,
                Enums.ScrollParamEntity.Area,
                Enums.ScrollParamValueType.Absolute, offset, false)
        end)
    end

    local function setRowBackColor(cells, colorHandle)
        if not colorHandle then
            return
        end
        for c = 1, NUM_COLS do
            pcall(function() cells[c].BackColor = colorHandle end)
        end
    end

    function Ui.create()
        local display = GetFocusDisplay()
        if not display then
            return nil, "no focused display"
        end
        local overlay = display.ScreenOverlay
        if not overlay then
            return nil, "no screen overlay"
        end

        local ui = { rowCells = {}, overlay = overlay }

        ui.display = display
        ui.window = overlay:Append("BaseInput")
        ui.window.Name = "PPMA3Window"
        ui.window.W = 580
        -- Pin to the display's lower-right corner (the overlay layout keeps
        -- it there as the window height changes) - same mechanism MA3's own
        -- windows use in their uixml definitions. The right margin steps the
        -- window left so it does not cover the view-button column; tune the
        -- third value if the view bar width differs on other displays.
        pcall(function()
            ui.window.AlignmentH = "Right"
            ui.window.AlignmentV = "Bottom"
            ui.window.Margin = "0,0,80,0" -- left,top,right,bottom
        end)
        ui.window.H = 300
        ui.window.MinSize = "400,160"
        ui.window.AutoClose = "No"
        ui.window.CloseOnEscape = "No"
        ui.window.Columns = 1
        ui.window.Rows = 3
        ui.window[1][1].SizePolicy = "Fixed"
        ui.window[1][1].Size = tostring(TITLE_HEIGHT)
        ui.window[1][2].SizePolicy = "Stretch"
        ui.window[1][3].SizePolicy = "Fixed"
        ui.window[1][3].Size = tostring(STATUS_HEIGHT)

        local titleBar = ui.window:Append("TitleBar")
        titleBar.Anchors = "0,0"
        titleBar.Columns = 2
        titleBar.Rows = 1
        titleBar[2][2].SizePolicy = "Fixed"
        titleBar[2][2].Size = "50"
        titleBar.Texture = "corner2"

        ui.title = titleBar:Append("TitleButton")
        ui.title.Text = "ProPresenter Playlist"
        ui.title.Anchors = "0,0"
        ui.title.Texture = "corner1"

        local closeButton = titleBar:Append("CloseButton")
        closeButton.Anchors = "1,0"
        closeButton.Texture = "corner2"

        -- Table lives in a scroll container (MA3's own dialog pattern) so
        -- long playlists scroll instead of clipping.
        local scroll = ui.window:Append("ScrollContainer")
        scroll.Anchors = "0,1"
        -- NOT ContentDriven: the container fills whatever space the window
        -- gives it (otherwise content dictates the height and vertical
        -- resizing is locked); only the inner ScrollBox measures content.
        pcall(function()
            scroll.ContentDriven = "No"
            scroll.ContentWidth = "No"
        end)
        ui.scrollBox = scroll:Append("ScrollBox")
        pcall(function()
            ui.scrollBox.ContentDriven = "Yes"
            ui.scrollBox.ContentWidth = "No"
        end)
        ui.grid = ui.scrollBox:Append("UILayoutGrid")

        -- Status row: message on the left, a real (clickable) Button on the
        -- right. TitleButton is only a title-bar label and ignores Clicked.
        local statusRow = ui.window:Append("UILayoutGrid")
        statusRow.Anchors = "0,2"
        statusRow.Columns = 2
        statusRow.Rows = 1
        statusRow[2][2].SizePolicy = "Fixed"
        statusRow[2][2].Size = "100"

        ui.status = statusRow:Append("UIObject")
        ui.status.Anchors = "0,0"
        ui.status.Text = "Starting..."
        ui.status.TextalignmentH = "Right"
        ui.status.HasHover = "No"
        ui.status.Padding = "10,2"

        ui.settingsButton = statusRow:Append("Button")
        ui.settingsButton.Anchors = "1,0"
        ui.settingsButton.Text = "Setup"
        ui.settingsButton.Textshadow = "No"

        -- Drag-resize handle, as used by MA3's own resizable dialogs
        pcall(function()
            local resizer = ui.window:Append("ResizeCorner")
            resizer.Anchors = "0,2"
            resizer.AlignmentH = "Right"
            resizer.AlignmentV = "Bottom"
        end)
        pcall(function()
            ui.window.MaxSize = string.format("%s,%s", display.W, display.H)
        end)

        return ui
    end

    -- Headless placeholder: lets the engine keep polling/syncing after the
    -- operator closes the window (the plugin is a headless data driver - the
    -- window is just one optional surface). Every render call becomes a
    -- no-op; the loop treats it as "alive" so it never exits on its own.
    function Ui.headless()
        return { headless = true }
    end

    function Ui.isAlive(ui)
        if ui and ui.headless then
            return true
        end
        if not ui or not ui.window then
            return false
        end
        -- The object-free API function is IsObjectValid (IsValid does not
        -- exist as a global on 2.3.2).
        local ok, valid = pcall(IsObjectValid, ui.window)
        if ok and type(valid) == "boolean" then
            return valid
        end
        -- Fallback if the API name ever changes: a deleted element errors
        -- on property access, a live one doesn't.
        return (pcall(function() return ui.window.Name end))
    end

    function Ui.destroy(ui)
        if not ui or ui.headless or not Ui.isAlive(ui) then
            return
        end
        -- MA3's Delete is parent:Delete(childIndex) - calling it on the
        -- window itself makes the API print a "Wrong parameter #2" error to
        -- the command line (even under pcall). Remove the window from its
        -- overlay by child index instead.
        pcall(function()
            for i = 1, ui.overlay:Count() do
                local child = ui.overlay:Ptr(i)
                if child and child.Name == "PPMA3Window" then
                    ui.overlay:Delete(i)
                    break
                end
            end
        end)
        if Ui.isAlive(ui) and ui.overlay then
            -- Fallback: clearing the overlay reliably removes the window.
            pcall(function() ui.overlay:ClearUIChildren() end)
        end
        if Ui.isAlive(ui) then
            ErrPrintf("PPMA3: could not remove previous window")
        end
    end

    function Ui.setTitle(ui, text)
        if ui.headless then return end
        ui.title.Text = text
    end

    function Ui.setStatus(ui, text)
        if ui.headless then return end
        ui.status.Text = text
    end

    -- Rebuilds the table grid for a new set of rows. Grid row 0 is the
    -- column-title row; data row r sits at grid row r.
    function Ui.buildTable(ui, rows)
        if ui.headless then return end
        ui.grid:ClearUIChildren()
        ui.rowCells = {}
        ui.grid.Columns = NUM_COLS
        ui.grid.Rows = math.max(#rows, 1) + 1
        pcall(function()
            for col, size in pairs(COL_SIZES) do
                if size then
                    ui.grid[2][col].SizePolicy = "Fixed"
                    ui.grid[2][col].Size = size
                end
            end
        end)
        -- Fixed row heights give the grid an intrinsic content height, which
        -- is what makes the surrounding scroll container able to scroll it.
        pcall(function()
            for i = 1, math.max(#rows, 1) + 1 do
                ui.grid[1][i].SizePolicy = "Fixed"
                ui.grid[1][i].Size = tostring(ROW_HEIGHT)
            end
        end)

        ui.defaultBackColor = nil
        for c = 1, NUM_COLS do
            local cell = ui.grid:Append("UIObject")
            cell.Anchors = string.format("%d,0", c - 1)
            cell.Text = COL_TITLES[c]
            cell.TextalignmentH = (c == 2) and "Left" or "Centre"
            cell.HasHover = "No"
            cell.Padding = "8,2"
            pcall(function() cell.Font = "Medium20" end)
            if c == 1 then
                -- Capture the true default background so un-highlighting can
                -- restore it (assigning a transparent color renders black).
                pcall(function() ui.defaultBackColor = cell.BackColor end)
            end
        end

        for r, row in ipairs(rows) do
            local cells = {}
            for c = 1, NUM_COLS do
                local cell = ui.grid:Append("UIObject")
                cell.Anchors = string.format("%d,%d", c - 1, r)
                -- name and groups left-aligned, numbers and marker centered
                cell.TextalignmentH = (c == 2 or c == 5) and "Left" or "Centre"
                cell.HasHover = "No"
                cell.Padding = "8,2"
                cell.Text = ""
                cells[c] = cell
            end
            cells[2].Text = row.name
            if row.kind == "header" then
                cells[2].TextalignmentH = "Centre"
                pcall(function() cells[2].Font = "Medium20" end)
                if row.headerColor then
                    setRowBackColor(cells, themeColor(row.headerColor))
                end
            end
            ui.rowCells[r] = cells
        end
        ui.highlightedRow = nil

        local wantedH = TITLE_HEIGHT + STATUS_HEIGHT
            + ROW_HEIGHT * (math.max(#rows, 1) + 1) + 10
        ui.window.H = math.min(wantedH, 900)
    end

    -- Updates per-poll dynamic state: active marker, slide index, totals,
    -- and the current/next group. activeRow may be nil.
    function Ui.updateDynamic(ui, rows, activeRow, slideIndex1Based, detailsByKey)
        if ui.headless then return end
        for r, row in ipairs(rows) do
            local cells = ui.rowCells[r]
            if cells then
                local isActive = (r == activeRow)
                local details = row.countKey and detailsByKey[row.countKey]
                cells[1].Text = isActive and ">" or ""
                cells[3].Text = (isActive and slideIndex1Based)
                    and tostring(slideIndex1Based) or ""
                if details then
                    cells[4].Text = tostring(details.count)
                end
                cells[5].Text = (isActive and details)
                    and Model.groupText(details, slideIndex1Based, " >\n") or ""
            end
        end

        -- Row highlight: only touch colors when the active row moves, and
        -- only if the default background was captured (restoring requires it).
        if ui.highlightedRow ~= activeRow and ui.defaultBackColor ~= nil then
            local old = ui.highlightedRow
            if old and ui.rowCells[old] then
                local oldRow = rows[old]
                setRowBackColor(ui.rowCells[old],
                    (oldRow and oldRow.headerColor)
                        and themeColor(oldRow.headerColor)
                        or ui.defaultBackColor)
            end
            if activeRow and ui.rowCells[activeRow] then
                setRowBackColor(ui.rowCells[activeRow],
                    themeColor(HIGHLIGHT_GREY, HIGHLIGHT_ALPHA))
                scrollRowNearTop(ui, activeRow)
            end
            ui.highlightedRow = activeRow
        end
    end
end

-- =========================================================================
-- App: polling state machine.
-- =========================================================================
local App = {}

do
    function App.readConfig()
        -- MA3's GetVar returns NO value (not nil) for unset variables, so
        -- results must land in a local before being passed to any function.
        local host = GetVar(UserVars(), VAR_HOST)
        local portRaw = GetVar(UserVars(), VAR_PORT)
        local port = (portRaw ~= nil) and tonumber(portRaw) or nil
        if host == nil or host == "" then
            host = DEFAULTS.host
        end
        if port == nil then
            port = DEFAULTS.port
        end
        -- Only count as configured once the saved target has connected at
        -- least once; until then the setup dialog auto-opens on start.
        local validated = GetVar(UserVars(), VAR_VALIDATED)
        local configured = GetVar(UserVars(), VAR_HOST) ~= nil
            and (validated == "1" or validated == 1)
        return host, port, configured
    end

    function App.markValidated()
        SetVar(UserVars(), VAR_VALIDATED, "1")
    end

    function App.writeConfig(host, port)
        SetVar(UserVars(), VAR_HOST, host)
        SetVar(UserVars(), VAR_PORT, tostring(port))
        SetVar(UserVars(), VAR_VALIDATED, "0") -- revalidate on next connect
    end

    -- Settings dialog via MessageBox with input fields (official API;
    -- TextInput proved unreliable from a plugin coroutine on 2.3.2).
    function App.promptSettings(host, port)
        local res = MessageBox({
            title = "ProPresenter Setup",
            message = "Address of the ProPresenter machine",
            commands = {
                { value = 1, name = "Ok" },
                { value = 0, name = "Cancel" },
            },
            inputs = {
                { name = "Host", value = host },
                { name = "Port", value = tostring(port), whiteFilter = "0123456789" },
            },
        })
        if type(res) ~= "table" or (res.result ~= 1 and res.success ~= true) then
            return host, port
        end
        local inputs = res.inputs or {}
        local newHost = inputs.Host
        if newHost == nil or newHost == "" then
            newHost = host
        end
        local newPort = (inputs.Port ~= nil) and tonumber(inputs.Port) or nil
        if newPort == nil or newPort < 1 or newPort > 65535 then
            newPort = port
        end
        return newHost, newPort
    end

    function App.new(socketLib)
        return {
            socket = socketLib,
            host = nil,
            port = nil,
            playlistUuid = nil,
            playlistName = nil,
            rows = {},
            rowsFingerprint = "",
            rowByItemUuid = {},
            rowByPresUuid = {},
            activeItemUuid = nil,
            detailsByKey = {},     -- countKey -> {count, groups} (session cache)
            countQueue = {},       -- {presUuid, arrUuid, key} awaiting fetch
            online = false,
            -- live sync (phantom sequence + highlight + control)
            syncModel = nil,       -- Cues.build result for the current playlist
            syncFingerprint = "",  -- Cues.fingerprint at last materialize
            appearances = nil,     -- Seq appearance allocator (lazy, per session)
            lastHighlight = nil,   -- cue number last driven (emit-on-change)
            lastSlideInfo = nil,   -- most recent slide_index (stream or poll)
            rebuildRequested = false, -- set by PPControl "rebuild" (FR-36)
            stream = nil,          -- Http stream for slide_index pushes
            streamInfo = nil,      -- last slideInfo delivered by the stream
            streamEver = false,    -- stream has delivered at least once
            streamFresh = false,   -- new stream data since last consumed
            streamRetryAt = 0,     -- earliest reopen time after a stream error
        }
    end

    -- Monitor/control mode (FR-30/32). Outside MA3 (desktop tests without a
    -- GetVar stub) the safe default is monitor-only.
    function App.readControlMode()
        if type(GetVar) ~= "function" then
            return false
        end
        local v = GetVar(UserVars(), VAR_CONTROL)
        return v == "1" or v == 1
    end

    function App.writeControlMode(enabled)
        SetVar(UserVars(), VAR_CONTROL, enabled and "1" or "0")
    end

    function App.getJson(state, path)
        local status, body = Http.get(state.socket, state.host, state.port,
            path, DEFAULTS.requestTimeout)
        if not status then
            return nil, body
        end
        if status ~= 200 then
            return nil, "HTTP " .. tostring(status) .. " for " .. path
        end
        local decoded, err = Json.decode(body)
        if not decoded then
            return nil, "bad JSON for " .. path .. ": " .. tostring(err)
        end
        return decoded
    end

    -- Loads playlist item list and refreshes the row model.
    function App.loadPlaylist(state, ui)
        local decoded, err = App.getJson(state,
            "/v1/playlist/" .. state.playlistUuid)
        if not decoded then
            return nil, err
        end
        local rows = Model.buildRows(decoded)
        local fingerprint = Model.rowsFingerprint(rows)
        if fingerprint ~= state.rowsFingerprint then
            state.rows = rows
            state.rowsFingerprint = fingerprint
            state.rowByItemUuid = {}
            state.rowByPresUuid = {}
            state.countQueue = {}
            local queued = {}
            for r, row in ipairs(rows) do
                if row.itemUuid then
                    state.rowByItemUuid[row.itemUuid] = r
                end
                if row.presUuid and not state.rowByPresUuid[row.presUuid] then
                    state.rowByPresUuid[row.presUuid] = r
                end
                if row.countKey and not state.detailsByKey[row.countKey]
                   and not queued[row.countKey] then
                    queued[row.countKey] = true
                    state.countQueue[#state.countQueue + 1] = {
                        presUuid = row.presUuid,
                        arrUuid = row.arrUuid,
                        key = row.countKey,
                    }
                end
            end
            Ui.buildTable(ui, rows)
        end
        return true
    end

    -- Fetches one queued slide count per tick to spread request load.
    function App.pumpCountQueue(state)
        local job = table.remove(state.countQueue, 1)
        if not job then
            return
        end
        local decoded = App.getJson(state, "/v1/presentation/" .. job.presUuid)
        if decoded then
            state.detailsByKey[job.key] = Model.presentationDetails(decoded, job.arrUuid)
        else
            -- retry later; push to back of queue
            state.countQueue[#state.countQueue + 1] = job
        end
    end

    -- ---- Live sync: streamed slide index (NFR-02) ----

    -- (Re)opens the push stream when none is active and the backoff allows.
    function App.ensureStream(state)
        if state.stream or state.socket.gettime() < state.streamRetryAt then
            return
        end
        state.stream = Http.streamOpen(state.socket, state.host, state.port,
            "/v1/presentation/slide_index?chunked=true")
        state.streamEver = false
    end

    -- Drains whatever the stream has right now (never blocks). On stream
    -- death: close, back off, let the polled fallback carry on.
    function App.pumpStream(state)
        if not state.stream then
            return
        end
        local bodies, err = Http.streamTick(state.stream)
        if not bodies then
            Http.streamClose(state.stream)
            state.stream = nil
            state.streamRetryAt = state.socket.gettime() + DEFAULTS.offlineInterval
            return err
        end
        local last = bodies[#bodies] -- coalesce: only the newest state matters
        if last then
            local decoded = Json.decode(last)
            if decoded then
                state.streamInfo = Model.parseSlideIndex(decoded)
                state.streamEver = true
                state.streamFresh = true
            end
        end
    end

    -- ---- Live sync: phantom sequence + highlight (FR-10..13, FR-35..37) ----

    -- Runs after a healthy poll (and between polls on stream pushes).
    -- exec executes a console command (Cmd on MA3, a capture in tests);
    -- onStep (optional) is the cooperative-yield seam for big rebuilds.
    function App.syncTick(state, exec, slideInfo, onStep)
        if not state.playlistUuid or #state.rows == 0 then
            return
        end
        if #state.countQueue > 0 then
            return -- counts still loading; the fingerprint would be provisional
        end
        if state.rebuildRequested then
            state.rebuildRequested = false
            state.syncFingerprint = "" -- force (FR-36)
        end
        local fp = Cues.fingerprint(state.playlistUuid, state.rows,
            state.detailsByKey)
        if fp ~= state.syncFingerprint then
            state.appearances = state.appearances or Seq.newAppearances()
            state.syncModel = Cues.build(state.rows, state.detailsByKey)
            Seq.materialize(exec, state.syncModel, state.playlistName, onStep,
                state.appearances)
            state.syncFingerprint = fp
            state.lastHighlight = nil -- re-issue after rebuild (FR-37)
        end
        if not state.syncModel then
            return
        end

        -- ProPresenter status is the single source of truth (FR-12). The
        -- active *item* comes from the slower playlist poll; when the slide
        -- stream is already showing a different presentation, the item is
        -- stale - trust the presentation uuid instead.
        local itemUuid = state.activeItemUuid
        if itemUuid and slideInfo and slideInfo.presUuid then
            local P = state.syncModel.byItem[itemUuid]
            local marker = P and state.syncModel.byNum[tostring(P)]
            if marker and marker.presUuid ~= slideInfo.presUuid then
                itemUuid = nil
            end
        end
        local slideIndex1 = nil
        if slideInfo and slideInfo.slideIndex ~= nil
           and not Json.isNull(slideInfo.slideIndex) then
            slideIndex1 = slideInfo.slideIndex + 1
        end
        local num = Cues.cueForStatus(state.syncModel, itemUuid,
            slideInfo and slideInfo.presUuid, slideIndex1)
        if num and num ~= state.lastHighlight then
            Seq.highlight(exec, num)
            state.lastHighlight = num
        end
    end

    -- ---- Live sync: control actions (PPControl backend, FR-20..24, 30..32) ----

    -- Creates the control macros (idempotent). The nested-quote form was
    -- verified by the live-sync probe (PQ-05 evidence: cmdline=true).
    local CONTROL_MACROS = {
        { "PP NextSlide", "next_slide" },
        { "PP PrevSlide", "prev_slide" },
        { "PP NextPres", "next_pres" },
        { "PP PrevPres", "prev_pres" },
        { "PP Rebuild", "rebuild" },
        { "MONITOR ONLY", "toggle_control" }, -- MACRO_TOGGLE, restyled live
        { "PP Stop", "stop" },
    }

    function App.installMacros(exec)
        for i, def in ipairs(CONTROL_MACROS) do
            local no = MACRO_BASE + i - 1
            exec(string.format("Store Macro %d /NoConfirm", no))
            exec(string.format('Label Macro %d "%s"', no, def[1]))
            exec(string.format("Store Macro %d.1 /NoConfirm", no))
            exec(string.format(
                "Set Macro %d.1 Property \"Command\" 'Plugin \"PPControl\" \"%s\"'",
                no, def[2]))
        end
        return string.format("macros %d..%d installed",
            MACRO_BASE, MACRO_BASE + #CONTROL_MACROS - 1)
    end

    -- Reflects the mode on the toggle macro (FR-31; PQ-04 verified).
    local function styleToggleMacro(exec, enabled)
        exec(string.format('Label Macro %d "%s"', MACRO_TOGGLE,
            enabled and "CONTROL ON" or "MONITOR ONLY"))
    end

    -- Executes one PPControl action in the caller's coroutine and returns
    -- operator feedback. Outbound HTTP rides the same non-blocking client
    -- as the poll loop (5.11); trigger endpoints answer 204.
    function App.controlAction(state, exec, action, value)
        local model = state.syncModel
        local currentP, currentS = nil, nil
        if model and state.lastHighlight and model.byNum[state.lastHighlight] then
            local cue = model.byNum[state.lastHighlight]
            currentP, currentS = cue.P, cue.S
        end
        local plan = Dispatch.plan({
            model = model or { presPs = {}, byNum = {}, byItem = {},
                               byPres = {}, countByP = {} },
            playlistUuid = state.playlistUuid,
            currentP = currentP,
            currentS = currentS,
            controlEnabled = App.readControlMode(),
        }, action, value)

        if plan.kind == "http" then
            local status, body = Http.get(state.socket, state.host, state.port,
                plan.path, DEFAULTS.requestTimeout)
            if status and status >= 200 and status < 300 then
                return action .. " sent"
            end
            return string.format("%s failed: %s%s", action,
                tostring(status or body), status == 404
                    and " (ProPresenter cannot do that from its current state)"
                    or "")
        elseif plan.kind == "rebuild" then
            state.rebuildRequested = true
            return "rebuild scheduled"
        elseif plan.kind == "toggle" then
            local enabled = not App.readControlMode()
            App.writeControlMode(enabled)
            styleToggleMacro(exec, enabled)
            return enabled and "CONTROL ENABLED" or "MONITOR ONLY"
        elseif plan.kind == "install" then
            return App.installMacros(exec)
        elseif plan.kind == "stop" then
            -- Asks the engine loop to exit fully (see main): the loop watches
            -- this flag and tears down the window + control hook on its next
            -- pass, which is the only way to stop a headless (window-closed)
            -- engine.
            _G.PPMA3_STOP = true
            return "engine stopping"
        end
        return plan.feedback or plan.kind
    end

    -- Publishes the control entry point for the PPControl shim plugin
    -- (same Lua VM). Cleared when the engine stops.
    function App.publishControl(state, exec)
        _G.PPMA3_CONTROL = function(action, value)
            return App.controlAction(state, exec, action, value)
        end
    end

    -- One poll cycle. Returns true if healthy, nil+err on communication loss.
    function App.tick(state, ui)
        local active, err = App.getJson(state, "/v1/playlist/active")
        if not active and err then
            return nil, err
        end

        -- ProPresenter only reports an "active playlist" for certain trigger
        -- paths; a presentation can be live while this endpoint returns nulls
        -- (verified against ProPresenter 21.3). Fall back to the *focused*
        -- playlist (what's selected in the sidebar), and as a last resort
        -- keep showing the last-known playlist rather than blanking.
        local activeInfo = Model.parsePlaylistPointer(active)
        local pointer = activeInfo
        if not pointer then
            local focused = App.getJson(state, "/v1/playlist/focused")
            pointer = focused and Model.parsePlaylistPointer(focused)
        end
        if pointer then
            if pointer.playlistUuid ~= state.playlistUuid then
                state.playlistUuid = pointer.playlistUuid
                state.playlistName = pointer.playlistName
                state.rowsFingerprint = "" -- force rebuild
            end
            -- Only playlist/active's item is authoritative for "live"; the
            -- focused item is just the sidebar selection, so ignore it and
            -- let the slide_index UUID match find the live row instead.
            state.activeItemUuid = activeInfo and activeInfo.itemUuid or nil
        end

        -- Slide index: push stream when it has delivered, polled fallback
        -- otherwise (the stream sends nothing until the first change).
        App.ensureStream(state)
        App.pumpStream(state)
        local slideInfo
        if state.stream and state.streamEver then
            slideInfo = state.streamInfo
        else
            local slideDecoded = App.getJson(state, "/v1/presentation/slide_index")
            slideInfo = slideDecoded and Model.parseSlideIndex(slideDecoded)
        end
        state.lastSlideInfo = slideInfo

        local modeSuffix = state.syncModel
            and (App.readControlMode() and " [CONTROL]" or " [MONITOR]") or ""

        if not state.playlistUuid then
            Ui.setTitle(ui, (slideInfo and slideInfo.presName)
                or "ProPresenter Playlist")
            Ui.buildTable(ui, {})
            Ui.setStatus(ui, string.format("Connected to %s:%d - no active playlist%s",
                state.host, state.port, modeSuffix))
            return true
        end

        local ok, loadErr = App.loadPlaylist(state, ui)
        if not ok then
            return nil, loadErr
        end

        App.pumpCountQueue(state)

        -- Active row: playlist/active item when reported, else match the live
        -- presentation from slide_index against the playlist rows.
        local activeRow = state.activeItemUuid
            and state.rowByItemUuid[state.activeItemUuid]
        if not activeRow and slideInfo and slideInfo.presUuid then
            activeRow = state.rowByPresUuid[slideInfo.presUuid]
        end

        -- Only show a slide number when the live presentation really is the
        -- one in the active row (operator may be presenting from the library).
        local activeRowData = activeRow and state.rows[activeRow]
        local slideIndex1 = nil
        if slideInfo and slideInfo.slideIndex ~= nil and
           not Json.isNull(slideInfo.slideIndex) and
           activeRowData and activeRowData.presUuid == slideInfo.presUuid then
            slideIndex1 = slideInfo.slideIndex + 1
        end

        Ui.setTitle(ui, state.playlistName or "ProPresenter Playlist")
        Ui.updateDynamic(ui, state.rows, activeRow, slideIndex1, state.detailsByKey)

        local pending = #state.countQueue
        Ui.setStatus(ui, string.format("Connected to %s:%d%s%s",
            state.host, state.port,
            pending > 0 and (" - loading slide counts (" .. pending .. ")") or "",
            modeSuffix))
        return true
    end
end

-- =========================================================================
-- Plugin entry point / main loop
-- =========================================================================
local function main()
    local okSocket, socketLib = pcall(require, "socket")
    if not okSocket then
        ErrPrintf("PPMA3: LuaSocket unavailable: %s", tostring(socketLib))
        return
    end

    -- Superseding token: clicking the plugin again replaces the running instance
    _G.PPMA3_INSTANCE = (_G.PPMA3_INSTANCE or 0) + 1
    local myInstance = _G.PPMA3_INSTANCE
    _G.PPMA3_STOP = false -- clear any stale stop request from a prior engine
    if _G.PPMA3_UI then
        Ui.destroy(_G.PPMA3_UI)
        _G.PPMA3_UI = nil
    end

    local state = App.new(socketLib)
    local configured
    state.host, state.port, configured = App.readConfig()

    -- Live sync: console command seam + PPControl backend. Published BEFORE
    -- the window is created so a window-create failure still leaves control
    -- working, and so this (superseding) instance owns the hook immediately.
    local execCmd = function(c) Cmd(c) end
    App.publishControl(state, execCmd)

    local ui, uiErr = Ui.create()
    if not ui then
        -- No window, but keep serving control headless rather than dying.
        ErrPrintf("PPMA3: cannot create window (%s); running headless",
            tostring(uiErr))
        ui = Ui.headless()
    end
    _G.PPMA3_UI = ui

    if not ui.headless then
        ui.settingsButton.PluginComponent = my_handle
        ui.settingsButton.Clicked = "OnSettingsClicked"
        signalTable.OnSettingsClicked = function()
            Printf("PPMA3: Setup clicked")
            _G.PPMA3_SETTINGS_REQUESTED = true
        end
    end

    -- First run in this show: prompt for the target right away instead of
    -- silently polling the (probably wrong) default address.
    if not configured then
        _G.PPMA3_SETTINGS_REQUESTED = true
    end

    Printf("PPMA3: started, polling %s:%d", state.host, state.port)
    local failureCount = 0

    while true do
        if _G.PPMA3_INSTANCE ~= myInstance then
            -- A newer instance has taken over and already republished the
            -- control hook and window. This (older) instance must NOT touch
            -- those shared globals on its way out, or it would nil the hook
            -- the new instance owns - the "engine not running" bug.
            Printf("PPMA3: superseded by new instance, stopping")
            return
        end
        if _G.PPMA3_STOP then
            Printf("PPMA3: stop requested, shutting down engine")
            Ui.destroy(ui)
            _G.PPMA3_UI = nil
            _G.PPMA3_CONTROL = nil
            Seq.off(execCmd) -- release the phantom sequence highlight
            return
        end
        -- Window closed: keep the engine running headless (it is a data
        -- driver; the sequence highlight and control keep working). Full
        -- stop is Plugin "PPControl" "stop".
        if not ui.headless and not Ui.isAlive(ui) then
            Printf("PPMA3: window closed, continuing headless "
                .. "(Plugin \"PPControl\" \"stop\" to end)")
            _G.PPMA3_UI = nil
            ui = Ui.headless()
        end

        if _G.PPMA3_SETTINGS_REQUESTED then
            _G.PPMA3_SETTINGS_REQUESTED = false
            Printf("PPMA3: opening setup dialog")
            local okPrompt, newHost, newPort =
                pcall(App.promptSettings, state.host, state.port)
            if not okPrompt then
                ErrPrintf("PPMA3: setup dialog failed: %s", tostring(newHost))
            elseif newHost ~= state.host or newPort ~= state.port then
                state.host, state.port = newHost, newPort
                App.writeConfig(newHost, newPort)
                state.playlistUuid = nil
                state.rowsFingerprint = ""
                state.online = false -- next healthy tick re-validates the target
                failureCount = 0
                Printf("PPMA3: target changed to %s:%d", newHost, newPort)
            end
        end

        local ok, healthy, err = pcall(App.tick, state, ui)
        if not ok then
            -- tick itself raised: log and keep the loop alive
            ErrPrintf("PPMA3: internal error: %s", tostring(healthy))
            healthy, err = nil, "internal error"
        end

        if healthy then
            failureCount = 0
            if not state.online then
                App.markValidated() -- saved target works; no more auto-prompts
            end
            state.online = true

            -- Live sync: rebuild if needed, then highlight (protected - a
            -- sync error must never take down the peek window loop)
            local okSync, syncErr = pcall(App.syncTick, state, execCmd,
                state.lastSlideInfo, function() coroutine.yield(0.01) end)
            if not okSync then
                ErrPrintf("PPMA3: sync error: %s", tostring(syncErr))
            end

            -- Between full polls, pump the push stream in short slices so a
            -- slide change moves the highlight in ~100 ms, not a full poll
            -- interval (NFR-02).
            local slice = DEFAULTS.pollInterval / 5
            for _ = 1, 4 do
                coroutine.yield(slice)
                if _G.PPMA3_INSTANCE ~= myInstance then
                    break
                end
                if state.stream then
                    pcall(App.pumpStream, state)
                    if state.streamFresh then
                        state.streamFresh = false
                        state.lastSlideInfo = state.streamInfo
                        pcall(App.syncTick, state, execCmd, state.streamInfo)
                    end
                end
            end
            coroutine.yield(slice)
        else
            failureCount = failureCount + 1
            if state.online or failureCount == 1 then
                Printf("PPMA3: connection problem: %s", tostring(err))
            end
            state.online = false
            Ui.setStatus(ui, string.format(
                "OFFLINE - cannot reach %s:%d (%s) - retrying every %ds",
                state.host, state.port, tostring(err), DEFAULTS.offlineInterval))
            coroutine.yield(DEFAULTS.offlineInterval)
        end
    end
end

-- Inside MA3, hand the entry point to the console. Under desktop Lua (tests),
-- export the pure internals instead.
if Printf ~= nil then
    return main
end
return {
    Json = Json,
    Http = Http,
    Model = Model,
    Cues = Cues,
    Dispatch = Dispatch,
    Seq = Seq,
    Ui = Ui,
    App = App,
    DEFAULTS = DEFAULTS,
}
