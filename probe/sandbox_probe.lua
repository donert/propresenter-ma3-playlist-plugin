-- Sandbox Probe for grandMA3 2.3.2
-- Validates the platform assumptions the ProPresenter playlist plugin depends on.
-- Run once from the plugin pool; results are printed to the Command Line History
-- (System Monitor) and summarized in a MessageBox at the end.
--
-- Edit these two lines to match your ProPresenter machine before running:
local PP_HOST = "192.168.229.203"
local PP_PORT = 1025

local pluginName, componentName, signalTable, my_handle = select(1, ...)

local results = {}

local function record(name, ok, detail)
    local line = string.format("%-26s %s  %s", name, ok and "PASS" or "FAIL", detail or "")
    results[#results + 1] = line
    Printf("[Probe] %s", line)
end

-- 1. Lua interpreter version
local function probeLuaVersion()
    record("Lua version", _VERSION == "Lua 5.4", _VERSION)
end

-- 2/3/4. LuaSocket: availability, blocking HTTP GET, non-blocking mode
local function probeSocket()
    local ok, socket = pcall(require, "socket")
    record("require('socket')", ok, ok and (socket._VERSION or "loaded") or tostring(socket))
    if not ok then
        return
    end

    -- Blocking HTTP GET against ProPresenter /version
    local tcp = socket.tcp()
    tcp:settimeout(2)
    local connected, cerr = tcp:connect(PP_HOST, PP_PORT)
    record("TCP connect", connected ~= nil,
        string.format("%s:%d %s", PP_HOST, PP_PORT, connected and "ok" or tostring(cerr)))
    if connected then
        tcp:send("GET /version HTTP/1.1\r\nHost: " .. PP_HOST ..
            "\r\nConnection: close\r\n\r\n")
        local statusLine, rerr = tcp:receive("*l")
        local body = nil
        if statusLine then
            -- drain headers, then read whatever body arrives before close
            repeat
                local line = tcp:receive("*l")
            until line == nil or line == ""
            body = tcp:receive("*a")
        end
        record("HTTP GET /version", statusLine ~= nil and statusLine:find("200") ~= nil,
            statusLine or tostring(rerr))
        if body and #body > 0 then
            record("Response body", true, body:sub(1, 60) .. "...")
        end
    end
    tcp:close()

    -- Non-blocking receive must return instantly with a "timeout" error
    local nb = socket.tcp()
    nb:settimeout(2)
    local nbConnected = nb:connect(PP_HOST, PP_PORT)
    if nbConnected then
        nb:settimeout(0)
        local t0 = socket.gettime()
        local data, nberr = nb:receive(1)
        local elapsed = socket.gettime() - t0
        record("Non-blocking receive", nberr == "timeout" and elapsed < 0.1,
            string.format("err=%s elapsed=%.4fs", tostring(nberr), elapsed))
    else
        record("Non-blocking receive", false, "connect failed, test skipped")
    end
    nb:close()
end

-- 5. Periodic execution mechanisms
local function probeTimers()
    record("Timer() function", type(Timer) == "function", "type=" .. type(Timer))
    local ok, err = pcall(coroutine.yield, 0.05)
    record("coroutine.yield(0.05)", ok, ok and "yield supported" or tostring(err))
end

-- 6. JSON: is anything built in? (plugin will bundle a decoder either way)
local function probeJson()
    local ok = pcall(require, "json")
    record("require('json')", ok, ok and "built-in json available" or "absent (bundling one is fine)")
end

-- 7. Show-file variable persistence (UserVars survive show save/load)
local function probeUserVars()
    SetVar(UserVars(), "SANDBOXPROBE", "hello")
    local v = GetVar(UserVars(), "SANDBOXPROBE")
    record("UserVars set/get", v == "hello", "value=" .. tostring(v))
end

-- 8. Overlay window with a 4-column text grid (the UI approach for the real plugin)
local function buildOverlay()
    local display = GetFocusDisplay()
    if not display then
        error("GetFocusDisplay() returned nil")
    end
    local overlay = display.ScreenOverlay
    if not overlay then
        error("display has no ScreenOverlay")
    end

    local win = overlay:Append("BaseInput")
    win.Name = "SandboxProbeWindow"
    win.W = 700
    win.H = 400
    win.MinSize = "300,200"
    win.AutoClose = "No"
    win.CloseOnEscape = "Yes"
    win.Columns = 1
    win.Rows = 2
    win[1][1].SizePolicy = "Fixed"
    win[1][1].Size = "60"
    win[1][2].SizePolicy = "Stretch"

    local titleBar = win:Append("TitleBar")
    titleBar.Anchors = "0,0"
    titleBar.Columns = 2
    titleBar.Rows = 1
    titleBar[2][2].SizePolicy = "Fixed"
    titleBar[2][2].Size = "50"
    titleBar.Texture = "corner2"

    local title = titleBar:Append("TitleButton")
    title.Text = "Sandbox Probe - overlay works"
    title.Anchors = "0,0"
    title.Texture = "corner1"

    local closeBtn = titleBar:Append("CloseButton")
    closeBtn.Anchors = "1,0"
    closeBtn.Texture = "corner2"

    local grid = win:Append("UILayoutGrid")
    grid.Anchors = "0,1"
    grid.Columns = 4
    grid.Rows = 3
    local sample = {
        { ">", "Presentation A", "2", "5" },
        { "",  "Presentation B", "",  "3" },
        { "",  "Presentation C", "",  "8" },
    }
    for r = 1, 3 do
        for c = 1, 4 do
            local cell = grid:Append("UIObject")
            cell.Anchors = string.format("%d,%d", c - 1, r - 1)
            cell.Text = sample[r][c]
            cell.TextalignmentH = "Left"
            cell.HasHover = "No"
            cell.Padding = "10,2"
        end
    end
end

local function probeOverlay()
    local ok, err = pcall(buildOverlay)
    record("Overlay window", ok, ok and "look for the probe window on screen" or tostring(err))
end

local function main()
    Printf("=== MA3 Sandbox Probe (target: %s:%d) ===", PP_HOST, PP_PORT)
    probeLuaVersion()
    probeSocket()
    probeTimers()
    probeJson()
    probeUserVars()
    probeOverlay()
    Printf("=== Probe complete ===")

    local summary = table.concat(results, "\n")
    pcall(MessageBox, {
        title = "Sandbox Probe Results",
        message = summary,
        commands = { { value = 1, name = "OK" } },
    })
end

return main
