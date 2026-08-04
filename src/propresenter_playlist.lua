-- ProPresenter Playlist for grandMA3 (target: v2.3.2)
-- Displays the active ProPresenter playlist in an overlay window and keeps it
-- updated by polling the ProPresenter openapi (v1) over LuaSocket.
--
-- Architecture (see docs/design.md):
--   Json  - bundled pure-Lua JSON decoder (deterministic across platforms)
--   Http  - non-blocking HTTP GET over LuaSocket; yields while waiting so the
--           console UI thread is never stalled, even with ProPresenter offline
--   Model - pure functions turning API JSON into row/table state
--   Ui    - overlay window built from the MA3 UI object model
--   App   - polling state machine tying it all together
--
-- Json/Http.parseResponse/Model are pure and are exercised by the off-console
-- test suite (tests/unit_tests.lua) under desktop Lua 5.4.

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

    -- /v1/presentation/{uuid} -> { count, groups }: the arrangement-expanded
    -- slide total plus the group name of every slide in play order.
    -- With an arrangement, groups repeat (Verse, Chorus, Verse...) and both
    -- the count and the sequence follow it, matching how slide_index counts.
    function Model.presentationDetails(decoded, arrangementUuid)
        local pres = decoded and decoded.presentation
        if not pres or Json.isNull(pres) then
            return { count = 0, groups = {} }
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
        local details = { count = 0, groups = {} }
        for _, group in ipairs(sequence) do
            local n = (not Json.isNull(group.slides)) and #group.slides or 0
            local name = (group.name ~= nil and not Json.isNull(group.name))
                and group.name or ""
            for _ = 1, n do
                details.count = details.count + 1
                details.groups[details.count] = name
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

    function Ui.isAlive(ui)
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
        if not ui or not Ui.isAlive(ui) then
            return
        end
        pcall(function() ui.window:Delete() end)
        if Ui.isAlive(ui) and ui.overlay then
            -- Delete() is not available on all UI elements; clearing the
            -- overlay the window was appended to reliably removes it.
            pcall(function() ui.overlay:ClearUIChildren() end)
        end
        if Ui.isAlive(ui) then
            ErrPrintf("PPMA3: could not remove previous window")
        end
    end

    function Ui.setTitle(ui, text)
        ui.title.Text = text
    end

    function Ui.setStatus(ui, text)
        ui.status.Text = text
    end

    -- Rebuilds the table grid for a new set of rows. Grid row 0 is the
    -- column-title row; data row r sits at grid row r.
    function Ui.buildTable(ui, rows)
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
        }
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

        local slideDecoded = App.getJson(state, "/v1/presentation/slide_index")
        local slideInfo = slideDecoded and Model.parseSlideIndex(slideDecoded)

        if not state.playlistUuid then
            Ui.setTitle(ui, (slideInfo and slideInfo.presName)
                or "ProPresenter Playlist")
            Ui.buildTable(ui, {})
            Ui.setStatus(ui, string.format("Connected to %s:%d - no active playlist",
                state.host, state.port))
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
        Ui.setStatus(ui, string.format("Connected to %s:%d%s",
            state.host, state.port,
            pending > 0 and (" - loading slide counts (" .. pending .. ")") or ""))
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
    if _G.PPMA3_UI then
        Ui.destroy(_G.PPMA3_UI)
        _G.PPMA3_UI = nil
    end

    local state = App.new(socketLib)
    local configured
    state.host, state.port, configured = App.readConfig()

    local ui, uiErr = Ui.create()
    if not ui then
        ErrPrintf("PPMA3: cannot create window: %s", tostring(uiErr))
        return
    end
    _G.PPMA3_UI = ui

    ui.settingsButton.PluginComponent = my_handle
    ui.settingsButton.Clicked = "OnSettingsClicked"
    signalTable.OnSettingsClicked = function()
        Printf("PPMA3: Setup clicked")
        _G.PPMA3_SETTINGS_REQUESTED = true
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
            Printf("PPMA3: superseded by new instance, stopping")
            return
        end
        if not Ui.isAlive(ui) then
            Printf("PPMA3: window closed, stopping")
            return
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
            coroutine.yield(DEFAULTS.pollInterval)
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
    Ui = Ui,
    App = App,
    DEFAULTS = DEFAULTS,
}
