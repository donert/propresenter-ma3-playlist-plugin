-- ProPresenter API probe (PQ-07 of live-sync-spec.md). Desktop-only: runs
-- under Lua 5.4 + LuaSocket against a real ProPresenter, like the live
-- integration test. From the repo root:
--
--   lua probe/pp_api_probe.lua <host> [port]             read-only checks
--   lua probe/pp_api_probe.lua <host> [port] --trigger   + trigger endpoints
--
-- Read-only mode answers: exact status endpoints/fields, whether slide_index
-- is arrangement-expanded (you advance slides by hand while it watches), and
-- whether chunked streaming is viable for the NFR-02 latency target.
-- --trigger additionally exercises the candidate outbound-control endpoints;
-- it CHANGES what ProPresenter displays, so use a test playlist only.
--
-- macOS: never 127.0.0.1 (FinderSync trap) - use the machine's LAN IP.

-- Flags and positionals may come in any order.
local positionals, allowTrigger = {}, false
for _, a in ipairs(arg) do
    if a == "--trigger" then
        allowTrigger = true
    elseif a:sub(1, 2) == "--" then
        print("unknown flag: " .. a)
        os.exit(1)
    else
        positionals[#positionals + 1] = a
    end
end
local host = positionals[1]
local port = tonumber(positionals[2]) or 1025
if not host then
    print("usage: lua probe/pp_api_probe.lua <host> [port] [--trigger]")
    os.exit(1)
end

-- LuaSocket lives in the luarocks tree, which plain `lua` does not search by
-- default; pull the rocks paths in ourselves so no shell setup is needed.
local okSocket, socket = pcall(require, "socket")
if not okSocket then
    local function addRocksPath(flag, key)
        local f = io.popen("luarocks path " .. flag .. " 2>/dev/null")
        if f then
            local p = f:read("*l")
            f:close()
            if p and #p > 0 then
                package[key] = package[key] .. ";" .. p
            end
        end
    end
    addRocksPath("--lr-path", "path")
    addRocksPath("--lr-cpath", "cpath")
    okSocket, socket = pcall(require, "socket")
end
if not okSocket then
    print("LuaSocket not found: " .. tostring(socket))
    print("install it with:  luarocks install luasocket")
    os.exit(1)
end
local plugin = dofile("src/propresenter_playlist.lua")
local Json, Http, Model = plugin.Json, plugin.Http, plugin.Model

-- Http.get cooperatively yields; on the desktop we pump it to completion.
local function run(fn, ...)
    local co = coroutine.create(fn)
    local res = table.pack(coroutine.resume(co, ...))
    while coroutine.status(co) ~= "dead" do
        socket.sleep(tonumber(res[2]) or 0.02)
        res = table.pack(coroutine.resume(co))
    end
    if not res[1] then
        error(res[2], 0)
    end
    return table.unpack(res, 2, res.n)
end

local function getJson(path)
    local status, body = run(Http.get, socket, host, port, path, 3)
    if not status then
        return nil, body
    end
    if status ~= 200 then
        return nil, "HTTP " .. tostring(status)
    end
    local decoded, err = Json.decode(body)
    if not decoded then
        return nil, "bad JSON: " .. tostring(err)
    end
    return decoded
end

local function report(name, ok, detail)
    print(string.format("%-38s %s  %s", name, ok and "PASS" or "FAIL",
        detail or ""))
end

local function pause(msg)
    io.write("\n>> " .. msg .. " - press Enter to continue (or 's' + Enter to skip): ")
    local answer = io.read("l")
    return answer ~= "s"
end

print(string.format("=== ProPresenter API probe (PQ-07) against %s:%d ===",
    host, port))
print(string.format("trigger tests: %s", allowTrigger and "ENABLED" or
    "disabled (pass --trigger to enable)"))

-- ========================= 1. Reachability / version =========================

local version, verr = getJson("/version")
report("GET /version", version ~= nil,
    version and string.format("%s %s (api %s)",
        tostring(version.name), tostring(version.host_description),
        tostring(version.api_version)) or verr)
if not version then
    print("cannot reach ProPresenter; aborting")
    os.exit(1)
end

-- ========================= 2. Status endpoints =========================

local active = getJson("/v1/playlist/active")
local activePtr = active and Model.parsePlaylistPointer(active)
report("GET /v1/playlist/active", active ~= nil,
    activePtr and ("playlist=" .. tostring(activePtr.playlistName)
        .. " item=" .. tostring(activePtr.itemUuid))
    or "reachable, but no active playlist reported (known 21.3 behavior)")

local focused = getJson("/v1/playlist/focused")
local focusedPtr = focused and Model.parsePlaylistPointer(focused)
report("GET /v1/playlist/focused", focused ~= nil,
    focusedPtr and ("playlist=" .. tostring(focusedPtr.playlistName)) or "no focus")

local pointer = activePtr or focusedPtr
local rows = {}
if pointer then
    local items = getJson("/v1/playlist/" .. pointer.playlistUuid)
    rows = items and Model.buildRows(items) or {}
    report("GET /v1/playlist/{uuid}", #rows > 0, #rows .. " items")
end

local slideDecoded = getJson("/v1/presentation/slide_index")
local slideInfo = slideDecoded and Model.parseSlideIndex(slideDecoded)
report("GET /v1/presentation/slide_index", slideDecoded ~= nil,
    slideInfo and string.format("pres=%s index=%s (0-based)",
        tostring(slideInfo.presName), tostring(slideInfo.slideIndex))
    or "no live presentation")

-- ========================= 3. Arrangement-expanded index watch =========================

if pause("WATCH TEST: in ProPresenter, present a song WITH AN ARRANGEMENT "
        .. "(repeated groups) and advance slides for ~20 s; the probe polls "
        .. "slide_index and prints every change") then
    local last, changes = nil, 0
    local deadline = socket.gettime() + 20
    while socket.gettime() < deadline do
        local decoded = getJson("/v1/presentation/slide_index")
        local info = decoded and Model.parseSlideIndex(decoded)
        local key = info and (tostring(info.presUuid) .. ":"
            .. tostring(info.slideIndex)) or "none"
        if key ~= last then
            if last ~= nil then
                changes = changes + 1
            end
            print(string.format("  %.3f  slide_index -> %s (%s)",
                socket.gettime(), info and tostring(info.slideIndex) or "none",
                info and tostring(info.presName) or "-"))
            last = key
        end
        socket.sleep(0.2)
    end
    report("slide_index watch", changes > 0, changes .. " changes seen; "
        .. "VERIFY: did the index pass the arrangement-expanded total "
        .. "(repeats counted), matching the docs/design.md finding?")
end

-- ========================= 4. Chunked streaming (NFR-02) =========================

-- ProPresenter v1 status endpoints accept ?chunked=true and then hold the
-- connection open, pushing a chunk on every change - if that works, the
-- highlight driver gets push latency instead of poll latency.
local function streamProbe(path, seconds)
    local tcp = socket.tcp()
    tcp:settimeout(3)
    local ok, cerr = tcp:connect(host, port)
    if not ok then
        return nil, "connect: " .. tostring(cerr)
    end
    tcp:send(string.format(
        "GET %s HTTP/1.1\r\nHost: %s:%d\r\nAccept: application/json\r\n\r\n",
        path, host, port))
    tcp:settimeout(0.1)
    local deadline = socket.gettime() + seconds
    local firstStatus, events = nil, 0
    while socket.gettime() < deadline do
        local data, rerr, partial = tcp:receive(4096)
        local got = data or partial
        if got and #got > 0 then
            if not firstStatus then
                firstStatus = got:match("^HTTP/%d%.%d (%d%d%d)")
            else
                events = events + 1
            end
            print(string.format("  %.3f  +%d bytes  %s", socket.gettime(),
                #got, (got:gsub("[\r\n]+", " "):sub(1, 100))))
        end
        if rerr == "closed" then
            print("  (server closed the stream)")
            break
        end
    end
    tcp:close()
    return firstStatus, events
end

if pause("STREAM TEST: keeps /v1/presentation/slide_index?chunked=true open "
        .. "for 15 s; advance slides during the window and note how fast "
        .. "chunks appear") then
    local status, events = streamProbe(
        "/v1/presentation/slide_index?chunked=true", 15)
    report("chunked slide_index stream", status == "200",
        string.format("status=%s update chunks=%s (each printed line above "
            .. "is a push; compare timestamps with your key presses)",
            tostring(status), tostring(events)))
end

-- ========================= 5. Trigger endpoints (outbound control) =========================

if allowTrigger then
    print("\n--- trigger endpoints (watch ProPresenter while these run) ---")

    -- Re-trigger the current slide first: observable but least disruptive.
    if slideInfo and slideInfo.presUuid and slideInfo.slideIndex then
        local path = string.format("/v1/presentation/%s/%d/trigger",
            slideInfo.presUuid, slideInfo.slideIndex)
        local _, terr = getJson(path)
        -- trigger endpoints return 204/no body; treat "HTTP 2xx or empty" as ok
        report("GET .../{uuid}/{index}/trigger", terr == nil
            or tostring(terr):match("^HTTP 2") ~= nil
            or tostring(terr):find("empty") ~= nil, tostring(terr or "ok")
            .. "  <- the arbitrary-jump (goto) call")
    else
        report("GET .../{uuid}/{index}/trigger", false,
            "skipped: no live presentation to re-trigger")
    end

    local candidates = {
        { "/v1/presentation/active/next/trigger", "next slide" },
        { "/v1/presentation/active/previous/trigger", "prev slide" },
        { "/v1/trigger/next", "next playlist item" },
        { "/v1/trigger/previous", "prev playlist item" },
    }
    for _, c in ipairs(candidates) do
        socket.sleep(1.5)
        local before = socket.gettime()
        local _, terr = getJson(c[1])
        local okCall = terr == nil or tostring(terr):match("^HTTP 2") ~= nil
            or tostring(terr):find("empty") ~= nil
        -- measure the status echo: how soon slide_index reflects the change
        local echoMs = nil
        if okCall then
            for _ = 1, 25 do
                local decoded = getJson("/v1/presentation/slide_index")
                local info = decoded and Model.parseSlideIndex(decoded)
                local key = info and (tostring(info.presUuid) .. ":"
                    .. tostring(info.slideIndex))
                if key and slideInfo and key ~= (tostring(slideInfo.presUuid)
                        .. ":" .. tostring(slideInfo.slideIndex)) then
                    echoMs = math.floor((socket.gettime() - before) * 1000)
                    slideInfo = info
                    break
                end
                socket.sleep(0.05)
            end
        end
        report("GET " .. c[1], okCall, string.format("%s; %s%s",
            tostring(terr or "ok"), c[2],
            echoMs and (", status echo in ~" .. echoMs .. " ms") or ""))
    end
    print("VERIFY in ProPresenter: did next/prev move slides (transport) and")
    print("did the playlist-item triggers move between presentations?")
else
    print("\n(trigger endpoint tests skipped - rerun with --trigger against a")
    print(" test playlist to exercise the outbound-control calls)")
end

print("\n=== probe complete - paste this output into docs/design.md (PQ-07) ===")
