-- Off-console unit tests for the pure logic in propresenter_playlist.lua.
-- Run from the repo root with:  lua tests/unit_tests.lua
-- Requires desktop Lua 5.4 (same version as grandMA3 2.3.2). No sockets, no
-- MA3 APIs: exercises Json, Http.parseResponse, and Model against the captured
-- ProPresenter 21.3 fixtures in test-assets/fixtures/.

local plugin = dofile("src/propresenter_playlist.lua")
local Json, Http, Model = plugin.Json, plugin.Http, plugin.Model

local passed, failed = 0, 0

local function check(name, condition, detail)
    if condition then
        passed = passed + 1
        print(string.format("PASS  %s", name))
    else
        failed = failed + 1
        print(string.format("FAIL  %s  %s", name, detail or ""))
    end
end

local function readFile(path)
    local f = assert(io.open(path, "r"), "missing fixture: " .. path)
    local content = f:read("*a")
    f:close()
    return content
end

local function fixture(name)
    local decoded, err = Json.decode(readFile("test-assets/fixtures/" .. name))
    assert(decoded, err)
    return decoded
end

-- ========================= Json decoder =========================

do
    local v = Json.decode('{"a": [1, 2.5, -3e2], "b": "x\\"y\\n", "c": true, "d": null}')
    check("json: object with mixed types", v ~= nil)
    check("json: array values", v.a[1] == 1 and v.a[2] == 2.5 and v.a[3] == -300)
    check("json: string escapes", v.b == 'x"y\n')
    check("json: booleans", v.c == true)
    check("json: null sentinel", Json.isNull(v.d) and not Json.isNull(v.c))

    local u = Json.decode('"caf\\u00e9"')
    check("json: unicode escape", u == "caf\u{e9}")

    check("json: empty containers",
        #Json.decode("[]") == 0 and next(Json.decode("{}")) == nil)

    local bad, err = Json.decode('{"unterminated": ')
    check("json: malformed input rejected", bad == nil and err ~= nil)

    local trailing = Json.decode('{} garbage')
    check("json: trailing garbage rejected", trailing == nil)

    check("json: whitespace tolerated", Json.decode('  { "a" : 1 }  ').a == 1)
end

-- ========================= Http.parseResponse =========================

do
    local status, body = Http.parseResponse(
        "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 7\r\n\r\n{\"a\":1}")
    check("http: content-length response", status == 200 and body == '{"a":1}')

    local status2, body2 = Http.parseResponse(
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n" ..
        "7\r\n{\"a\":1,\r\n6\r\n\"b\":2}\r\n0\r\n\r\n")
    check("http: chunked response", status2 == 200 and body2 == '{"a":1,"b":2}',
        tostring(body2))

    local status3, body3 = Http.parseResponse(
        "HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n{\"c\":3}")
    check("http: close-delimited response", status3 == 200 and body3 == '{"c":3}')

    local status4, err4 = Http.parseResponse("garbage with no structure")
    check("http: malformed response rejected", status4 == nil and err4 ~= nil)

    local status5 = Http.parseResponse(
        "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n")
    check("http: non-200 status reported", status5 == 404)
end

-- ========================= Model vs live fixtures =========================

do
    local active = Model.parsePlaylistPointer(fixture("playlist_active.json"))
    check("model: active playlist parsed", active ~= nil)
    check("model: active playlist uuid",
        active.playlistUuid == "BF22F078-B00F-4EB4-80B8-5A5B36E7F7D0")
    check("model: active item uuid",
        active.itemUuid == "F81A560F-876B-44ED-9470-22777E59B9A1")

    local focused = Model.parsePlaylistPointer(fixture("playlist_focused.json"))
    check("model: focused playlist parsed (top-level shape)",
        focused ~= nil and focused.playlistUuid == "BF22F078-B00F-4EB4-80B8-5A5B36E7F7D0",
        focused and focused.playlistUuid or "nil")
    check("model: focused playlist name", focused.playlistName == "MA3 Plugin Test Playlist")

    local noActive = Model.parsePlaylistPointer(Json.decode(
        '{"presentation": {"playlist": null, "item": null, "playlist_item": null},' ..
        ' "announcements": {"playlist": null, "item": null, "playlist_item": null}}'))
    check("model: no active playlist handled", noActive == nil)

    local rows = Model.buildRows(fixture("playlist_items.json"))
    check("model: row count", #rows == 7, "got " .. #rows)
    check("model: placeholder mapped to 'other'", rows[1].kind == "other")
    check("model: header kind", rows[2].kind == "header" and rows[4].kind == "header")
    check("model: presentation kind", rows[3].kind == "presentation")
    check("model: presentation target uuid",
        rows[3].presUuid == "AE39E643-F347-4447-B592-8AEF9E027545")
    check("model: header has no presentation uuid", rows[2].presUuid == nil)
    check("model: long name preserved",
        rows[7].name:find("very long name") ~= nil)

    check("model: slide count 3", Model.slideCount(fixture("presentation_3slides.json")) == 3)
    check("model: slide count 1", Model.slideCount(fixture("presentation_1slide.json")) == 1)

    -- Arrangements repeat groups; the total must follow the arrangement
    -- sequence (observed live: unique groups 25, arrangement total 43).
    local arranged = Json.decode([[{
        "presentation": {
            "groups": [
                {"uuid": "G-A", "name": "Verse",  "slides": [1, 2]},
                {"uuid": "G-B", "name": "Chorus", "slides": [1, 2, 3]},
                {"uuid": "G-C", "name": "Bridge", "slides": [1, 2, 3, 4]}
            ],
            "arrangements": [
                {"id": {"uuid": "ARR-1", "name": "sunday"},
                 "groups": ["G-A", "G-B", "G-A", "G-C", "G-A"]}
            ],
            "current_arrangement": ""
        }
    }]])
    check("model: count without arrangement = unique groups",
        Model.slideCount(arranged) == 9)
    check("model: count with arrangement follows sequence",
        Model.slideCount(arranged, "ARR-1") == 13,
        tostring(Model.slideCount(arranged, "ARR-1")))
    check("model: unknown arrangement falls back to unique",
        Model.slideCount(arranged, "ARR-MISSING") == 9)

    local arrangedRows = Model.buildRows(Json.decode([[{
        "items": [
            {"id": {"uuid": "ITEM-1", "name": "Song"},
             "type": "presentation",
             "presentation_info": {"presentation_uuid": "PRES-1",
                                   "arrangement_uuid": "ARR-1",
                                   "arrangement_name": "sunday"}},
            {"id": {"uuid": "ITEM-2", "name": "NoArr"},
             "type": "presentation",
             "presentation_info": {"presentation_uuid": "PRES-1",
                                   "arrangement_uuid": "",
                                   "arrangement_name": ""}}
        ]
    }]]))
    check("model: row captures arrangement uuid",
        arrangedRows[1].arrUuid == "ARR-1" and arrangedRows[2].arrUuid == nil)
    check("model: same presentation, different arrangement = different cache key",
        arrangedRows[1].countKey ~= arrangedRows[2].countKey)

    -- Group sequence and the Groups column text
    local details = Model.presentationDetails(arranged, "ARR-1")
    check("model: details count matches arrangement", details.count == 13)
    check("model: group sequence follows arrangement",
        details.groups[1] == "Verse" and details.groups[3] == "Chorus"
        and details.groups[6] == "Verse" and details.groups[8] == "Bridge"
        and details.groups[13] == "Verse",
        table.concat(details.groups, ","))
    check("model: group text current > next (same group)",
        Model.groupText(details, 1) == "Verse > Verse")
    check("model: group text across group boundary",
        Model.groupText(details, 2) == "Verse > Chorus",
        Model.groupText(details, 2))
    check("model: group text on last slide",
        Model.groupText(details, 13) == "Verse > (end)")
    check("model: group text custom separator",
        Model.groupText(details, 2, " >\n") == "Verse >\nChorus")
    check("model: group text past end is empty",
        Model.groupText(details, 14) == "")
    check("model: group text with unnamed groups is empty",
        Model.groupText(Model.presentationDetails(fixture("presentation_3slides.json")), 1) == "")

    -- Header colors from the playlist items
    local colorRows = Model.buildRows(fixture("playlist_items.json"))
    check("model: header color captured",
        colorRows[2].headerColor ~= nil and colorRows[2].headerColor.r == 1.0
        and colorRows[2].headerColor.b == 0.0)
    check("model: non-header rows have no color",
        colorRows[1].headerColor == nil and colorRows[3].headerColor == nil)

    local slideInfo = Model.parseSlideIndex(fixture("presentation_slide_index.json"))
    check("model: slide index parsed", slideInfo ~= nil)
    check("model: slide index is 0-based in API", slideInfo.slideIndex == 0)
    check("model: slide index presentation uuid",
        slideInfo.presUuid == "AE39E643-F347-4447-B592-8AEF9E027545")

    local fp1 = Model.rowsFingerprint(rows)
    local rows2 = Model.buildRows(fixture("playlist_items.json"))
    check("model: fingerprint stable", fp1 == Model.rowsFingerprint(rows2))
    rows2[3].name = "renamed"
    check("model: fingerprint detects change", fp1 ~= Model.rowsFingerprint(rows2))

    check("model: empty playlist yields no rows", #Model.buildRows(Json.decode("{}")) == 0)
end

-- ========================= App config (MA3 no-value quirks) =========================
-- MA3's GetVar returns NO value at all (not nil) for unset variables, and a
-- cancelled TextInput may do the same. Regression tests for the first-run
-- crash: "bad argument #1 to 'tonumber' (value expected)".

do
    local App, DEFAULTS = plugin.App, plugin.DEFAULTS
    local store = {}
    _G.UserVars = function() return "uservars-handle" end
    _G.GetVar = function(_, name)
        if store[name] == nil then
            return -- no value, exactly like MA3
        end
        return store[name]
    end
    _G.SetVar = function(_, name, value) store[name] = value end

    local host, port, configured = App.readConfig()
    check("config: defaults when vars never set",
        host == DEFAULTS.host and port == DEFAULTS.port and configured == false,
        tostring(host) .. ":" .. tostring(port))

    App.writeConfig("10.0.0.5", 9999)
    host, port, configured = App.readConfig()
    check("config: stored values read back", host == "10.0.0.5" and port == 9999)
    check("config: unvalidated target counts as unconfigured", configured == false)

    App.markValidated()
    host, port, configured = App.readConfig()
    check("config: validated target counts as configured", configured == true)

    App.writeConfig("10.0.0.6", 9999)
    host, port, configured = App.readConfig()
    check("config: settings change clears validation", configured == false)

    store.PPMA3PORT = "not-a-number"
    host, port = App.readConfig()
    check("config: garbage port falls back to default", port == DEFAULTS.port)

    -- Settings dialog (MessageBox with inputs)
    _G.MessageBox = function() return end -- dialog failed: no value
    local h, p = App.promptSettings("1.2.3.4", 1025)
    check("config: failed dialog keeps old values", h == "1.2.3.4" and p == 1025)

    _G.MessageBox = function() return { result = 0, inputs = { Host = "9.9.9.9", Port = "2000" } } end
    h, p = App.promptSettings("1.2.3.4", 1025)
    check("config: cancel keeps old values", h == "1.2.3.4" and p == 1025)

    _G.MessageBox = function() return { result = 1, inputs = { Host = "5.6.7.8", Port = "2000" } } end
    h, p = App.promptSettings("1.2.3.4", 1025)
    check("config: ok applies new values", h == "5.6.7.8" and p == 2000)

    _G.MessageBox = function() return { result = 1, inputs = { Host = "", Port = "99999" } } end
    h, p = App.promptSettings("1.2.3.4", 1025)
    check("config: empty host / bad port fall back", h == "1.2.3.4" and p == 1025)
end

-- ========================= Summary =========================

print(string.format("\n%d passed, %d failed", passed, failed))
os.exit(failed == 0 and 0 or 1)
