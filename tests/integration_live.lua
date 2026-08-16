-- Live integration test: runs the plugin's real polling engine (App.tick,
-- Http.get over actual sockets, Json, Model) under desktop Lua against a
-- running ProPresenter, with the MA3 UI layer replaced by a console renderer.
--
-- Usage:  eval "$(luarocks path)"
--         lua tests/integration_live.lua <host> [port] [ticks]
--
-- Exits 0 when every tick succeeds AND a deliberate connect to a dead port
-- fails cleanly (error path verification).

local plugin = dofile("src/propresenter_playlist.lua")
local App, Ui = plugin.App, plugin.Ui
local socket = require("socket")

local host = arg[1] or "192.168.229.203"
local port = tonumber(arg[2] or "1025")
local ticks = tonumber(arg[3] or "5")

-- Replace the MA3 UI layer with a console renderer. App.tick closes over the
-- same Ui table, so swapping its fields redirects all UI calls here.
local fakeUi = { title = "", status = "", lines = {} }
Ui.buildTable = function(ui, rows)
    ui.rows = rows
end
Ui.updateDynamic = function(ui, rows, activeRow, slideIndex1, detailsByKey)
    ui.lines = {}
    for r, row in ipairs(rows) do
        local marker = (r == activeRow) and ">" or " "
        local current = (r == activeRow and slideIndex1)
            and tostring(slideIndex1) or ""
        local details = row.countKey and detailsByKey[row.countKey]
        local total = details and tostring(details.count) or ""
        local groups = (r == activeRow and details)
            and plugin.Model.groupText(details, slideIndex1) or ""
        ui.lines[r] = string.format("  %s | %-78s | %3s | %3s | %s",
            marker, row.name, current, total, groups)
    end
end
Ui.setTitle = function(ui, t) ui.title = t end
Ui.setStatus = function(ui, s) ui.status = s end

-- Drives one App.tick to completion, servicing coroutine.yield(t) with sleeps
-- exactly as the MA3 runtime would.
local function runTick(state)
    local co = coroutine.create(function() return App.tick(state, fakeUi) end)
    local ok, a, b = coroutine.resume(co)
    while ok and coroutine.status(co) == "suspended" do
        socket.sleep(a or 0.02)
        ok, a, b = coroutine.resume(co)
    end
    if not ok then
        error(a)
    end
    return a, b
end

local state = App.new(socket)
state.host, state.port = host, port

-- Live-sync command capture: the phantom-sequence materialize + highlight
-- commands the engine would send to the console (TC-I01), collected across
-- ticks and printed at the end.
local syncCmds = {}
local syncExec = function(c) syncCmds[#syncCmds + 1] = c end

print(string.format("=== Live integration: %s:%d, %d ticks ===", host, port, ticks))
local allHealthy = true
for i = 1, ticks do
    local t0 = socket.gettime()
    local healthy, err = runTick(state)
    if healthy then
        local okSync, syncErr = pcall(App.syncTick, state, syncExec,
            state.lastSlideInfo)
        if not okSync then
            print("  SYNC ERROR: " .. tostring(syncErr))
            allHealthy = false
        end
    end
    local elapsed = socket.gettime() - t0
    print(string.format("--- tick %d (%.0f ms) healthy=%s %s",
        i, elapsed * 1000, tostring(healthy ~= nil), err or ""))
    if not healthy then
        allHealthy = false
    end
    print("  TITLE:  " .. fakeUi.title)
    print("  STATUS: " .. fakeUi.status)
    for _, line in ipairs(fakeUi.lines) do
        print(line)
    end
    socket.sleep(0.5)
end

print("=== Live-sync command stream (captured, not executed) ===")
for _, c in ipairs(syncCmds) do
    print("  SYNC: " .. c)
end

-- Error-path check: a dead port must fail fast and cleanly, not hang or raise.
print("=== Error path: connecting to dead port 59999 ===")
local deadState = App.new(socket)
deadState.host, deadState.port = host, 59999
local t0 = socket.gettime()
local okDead, healthyDead, errDead = pcall(runTick, deadState)
local elapsedDead = socket.gettime() - t0
local errPathOk = okDead and healthyDead == nil and errDead ~= nil
    and elapsedDead < plugin.DEFAULTS.requestTimeout + 1
print(string.format("dead port: healthy=%s err=%s elapsed=%.1fs -> %s",
    tostring(healthyDead), tostring(errDead), elapsedDead,
    errPathOk and "PASS" or "FAIL"))

if allHealthy and errPathOk then
    print("\nINTEGRATION PASS")
    os.exit(0)
end
print("\nINTEGRATION FAIL")
os.exit(1)
