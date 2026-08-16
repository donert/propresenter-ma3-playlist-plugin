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

-- ========================= Cues (live sync: playlist -> cue model) =========================
-- TC-U01..TC-U04 of live-sync-spec.md section 9.

do
    local Cues = plugin.Cues

    -- --- TC-U01: numbering, header cues, ordering (canonical fixture) ---
    local rows = Model.buildRows(fixture("playlist_items.json"))
    local detailsByKey = {}
    for _, row in ipairs(rows) do
        if row.countKey and not detailsByKey[row.countKey] then
            if row.presUuid == "AE39E643-F347-4447-B592-8AEF9E027545" then
                detailsByKey[row.countKey] = Model.presentationDetails(
                    fixture("presentation_3slides.json"))
            else
                detailsByKey[row.countKey] =
                    { count = 1, groups = { "" },
                      slides = { { group = "", label = "", text = "" } } }
            end
        end
    end

    local model = Cues.build(rows, detailsByKey)
    check("cues: complete with all counts cached", model.complete == true)
    check("cues: one marker cue per playlist item",
        model.byNum["1"] ~= nil and model.byNum["7"] ~= nil
        and model.byNum["8"] == nil)
    check("cues: marker kinds follow item kinds",
        model.byNum["1"].itemKind == "other"
        and model.byNum["2"].itemKind == "header"
        and model.byNum["3"].itemKind == "presentation")
    check("cues: marker named after the item",
        model.byNum["2"].name == "Header 1", model.byNum["2"].name)
    check("cues: slide cues numbered P.S",
        model.byNum["3.01"] ~= nil and model.byNum["3.03"] ~= nil
        and model.byNum["3.04"] == nil)
    local markerAt
    for i, cue in ipairs(model.cues) do
        if cue.num == "3" then
            markerAt = i
            break
        end
    end
    check("cues: slides follow their presentation marker in order",
        markerAt ~= nil
        and model.cues[markerAt + 1].num == "3.01"
        and model.cues[markerAt + 2].num == "3.02"
        and model.cues[markerAt + 3].num == "3.03")
    check("cues: three-digit scheme for large presentations",
        Cues.slideNumber(2, 5, 120) == "2.005"
        and Cues.slideNumber(2, 5, 99) == "2.05")

    -- Map round-trip (FR-07): status -> cue and cue -> target
    check("cues: item uuid resolves to P",
        model.byItem[rows[3].itemUuid] == 3)
    check("cues: status -> slide cue via item uuid",
        Cues.cueForStatus(model, rows[3].itemUuid, rows[3].presUuid, 2) == "3.02")
    check("cues: status -> slide cue via presentation uuid fallback",
        Cues.cueForStatus(model, nil,
            "AE39E643-F347-4447-B592-8AEF9E027545", 3) == "3.03")
    check("cues: out-of-range slide falls back to the marker",
        Cues.cueForStatus(model, rows[3].itemUuid, rows[3].presUuid, 9) == "3")
    check("cues: unknown target yields nil",
        Cues.cueForStatus(model, "NOPE", "NOPE", 1) == nil)
    check("cues: reverse map returns the jump target",
        model.byNum["3.02"].presUuid == rows[3].presUuid
        and model.byNum["3.02"].S == 2)

    -- Incomplete details: markers only, flagged for a later rebuild
    local partial = Cues.build(rows, {})
    check("cues: missing counts flag the model incomplete",
        partial.complete == false and partial.byNum["3.01"] == nil
        and partial.byNum["3"] ~= nil)
    check("cues: incomplete status resolves to the marker",
        Cues.cueForStatus(partial, rows[3].itemUuid, rows[3].presUuid, 2) == "3")

    -- --- TC-U02: arrangement expansion round-trips ---
    local arrangedPres = Json.decode([[{
        "presentation": {
            "groups": [
                {"uuid": "G-A", "name": "Verse", "slides": [
                    {"label": "", "text": "Verse line 1\nsecond"},
                    {"label": "", "text": "Verse line 2"}]},
                {"uuid": "G-B", "name": "Chorus", "slides": [
                    {"label": "", "text": "Chorus 1"},
                    {"label": "", "text": "Chorus 2"},
                    {"label": "", "text": "Chorus 3"}]},
                {"uuid": "G-C", "name": "Bridge", "slides": [
                    {"label": "", "text": "B1"}, {"label": "", "text": "B2"},
                    {"label": "", "text": "B3"}, {"label": "", "text": "B4"}]}
            ],
            "arrangements": [
                {"id": {"uuid": "ARR-1", "name": "sunday"},
                 "groups": ["G-A", "G-B", "G-A", "G-C", "G-A"]}
            ]
        }
    }]])
    local arrRows = Model.buildRows(Json.decode([[{
        "items": [
            {"id": {"uuid": "ITEM-SONG", "name": "Song"},
             "type": "presentation",
             "presentation_info": {"presentation_uuid": "PRES-1",
                                   "arrangement_uuid": "ARR-1"}}
        ]
    }]]))
    local arrDetails = Model.presentationDetails(arrangedPres, "ARR-1")
    check("cues: details carry per-slide text in play order",
        arrDetails.slides[1].text == "Verse line 1\nsecond"
        and arrDetails.slides[3].group == "Chorus"
        and arrDetails.slides[6].text == "Verse line 1\nsecond")
    local arrModel = Cues.build(arrRows,
        { [arrRows[1].countKey] = arrDetails })
    check("cues: arrangement-expanded slide cue count",
        arrModel.byNum["1.13"] ~= nil and arrModel.byNum["1.14"] == nil)
    check("cues: repeated group appears at repeated positions",
        arrModel.byNum["1.01"].name == "Verse"
        and arrModel.byNum["1.06"].name == "Verse"
        and arrModel.byNum["1.13"].name == "Verse")
    check("cues: arrangement round-trip status <-> cue",
        Cues.cueForStatus(arrModel, "ITEM-SONG", "PRES-1", 8) == "1.08"
        and arrModel.byNum["1.08"].S == 8
        and arrModel.byNum["1.08"].name == "Bridge")

    -- --- TC-U03: cue name fallback chain and notes ---
    local namePres = Json.decode([[{
        "presentation": {
            "groups": [
                {"uuid": "G-1", "name": "Verse 1", "slides": [
                    {"label": "", "text": "ignored, group label wins"}]},
                {"uuid": "G-2", "name": "", "slides": [
                    {"label": "", "text": "Amazing grace how sweet the sound\nthat saved a wretch like me"},
                    {"label": "", "text": ""}]}
            ],
            "arrangements": []
        }
    }]])
    local nameRows = Model.buildRows(Json.decode([[{
        "items": [
            {"id": {"uuid": "ITEM-N", "name": "Names"},
             "type": "presentation",
             "presentation_info": {"presentation_uuid": "PRES-N"}}
        ]
    }]]))
    local nameModel = Cues.build(nameRows,
        { [nameRows[1].countKey] = Model.presentationDetails(namePres) })
    check("cues: name uses group label when present",
        nameModel.byNum["1.01"].name == "Verse 1")
    check("cues: name falls back to truncated first text line",
        nameModel.byNum["1.02"].name == "Amazing grace how sweet the...",
        nameModel.byNum["1.02"].name)
    check("cues: name falls back to Slide {S}",
        nameModel.byNum["1.03"].name == "Slide 3")
    check("cues: note joins the first two text lines",
        nameModel.byNum["1.02"].note ==
            "Amazing grace how sweet the sound / that saved a wretch like me",
        nameModel.byNum["1.02"].note)
    check("cues: empty text yields empty note",
        nameModel.byNum["1.03"].note == "")

    -- --- TC-U04: fingerprint changes iff uuid/presentations/counts change ---
    local fpUuid = "PL-UUID-1"
    local fp = Cues.fingerprint(fpUuid, rows, detailsByKey)
    check("fingerprint: stable across identical rebuilds",
        fp == Cues.fingerprint(fpUuid,
            Model.buildRows(fixture("playlist_items.json")), detailsByKey))
    check("fingerprint: playlist uuid change detected",
        fp ~= Cues.fingerprint("PL-UUID-2", rows, detailsByKey))

    local renamed = Model.buildRows(fixture("playlist_items.json"))
    renamed[2].name = "Renamed Header"
    check("fingerprint: header rename deliberately ignored",
        fp == Cues.fingerprint(fpUuid, renamed, detailsByKey))

    local swapped = Model.buildRows(fixture("playlist_items.json"))
    swapped[3].countKey = "OTHER-PRES|"
    check("fingerprint: presentation identity change detected",
        fp ~= Cues.fingerprint(fpUuid, swapped, detailsByKey))

    local grown = {}
    for k, v in pairs(detailsByKey) do
        grown[k] = v
    end
    grown[rows[3].countKey] =
        { count = 4, groups = {}, slides = {} }
    check("fingerprint: slide count change detected",
        fp ~= Cues.fingerprint(fpUuid, rows, grown))
    check("fingerprint: pending counts are provisional",
        fp ~= Cues.fingerprint(fpUuid, rows, {}))
end

-- ========================= Dispatch (live sync: PPControl decisions) =========================
-- TC-U05 (control-mode gate) and TC-U06 (transport target math).

do
    local Cues, Dispatch = plugin.Cues, plugin.Dispatch

    -- Canonical fixture playlist: presentations at P=3 (3 slides), P=5, P=7
    -- (1 slide each after the generic fill-in), headers at 2/4/6, other at 1.
    local rows = Model.buildRows(fixture("playlist_items.json"))
    local detailsByKey = {}
    for _, row in ipairs(rows) do
        if row.countKey and not detailsByKey[row.countKey] then
            if row.presUuid == "AE39E643-F347-4447-B592-8AEF9E027545" then
                detailsByKey[row.countKey] = Model.presentationDetails(
                    fixture("presentation_3slides.json"))
            else
                detailsByKey[row.countKey] =
                    { count = 1, groups = { "" },
                      slides = { { group = "", label = "", text = "" } } }
            end
        end
    end
    local model = Cues.build(rows, detailsByKey)
    local PL = "PL-UUID"
    local ctx = { model = model, playlistUuid = PL,
                  currentP = 3, controlEnabled = true }

    -- TC-U05: monitor-only gate
    local off = { model = model, playlistUuid = PL,
                  currentP = 3, controlEnabled = false }
    local blocked = Dispatch.plan(off, "next_slide")
    check("dispatch: monitor-only blocks transport",
        blocked.kind == "blocked" and blocked.feedback:find("monitor") ~= nil)
    check("dispatch: monitor-only blocks goto",
        Dispatch.plan(off, "goto", "3.02").kind == "blocked")
    check("dispatch: rebuild allowed in monitor-only",
        Dispatch.plan(off, "rebuild").kind == "rebuild")
    check("dispatch: toggle allowed in monitor-only",
        Dispatch.plan(off, "toggle_control").kind == "toggle")

    -- TC-U06: transport targets. Slide transport is computed from the model
    -- (on-console finding: ProPresenter 404s active/previous/trigger when it
    -- cannot step); native endpoints only when the position is unknown.
    local at = function(P, S)
        return { model = model, playlistUuid = PL, currentP = P, currentS = S,
                 controlEnabled = true }
    end
    check("dispatch: next_slide steps within the presentation",
        Dispatch.plan(at(3, 1), "next_slide").path
            == "/v1/presentation/AE39E643-F347-4447-B592-8AEF9E027545/1/trigger")
    check("dispatch: next_slide crosses into the next presentation",
        Dispatch.plan(at(3, 3), "next_slide").path
            == "/v1/playlist/PL-UUID/4/trigger")
    check("dispatch: prev_slide crosses to the previous last slide",
        Dispatch.plan(at(5, 1), "prev_slide").path
            == "/v1/presentation/AE39E643-F347-4447-B592-8AEF9E027545/2/trigger")
    check("dispatch: prev_slide at the service start no-ops",
        Dispatch.plan(at(3, 1), "prev_slide").kind == "noop")
    check("dispatch: next_slide at the service end no-ops",
        Dispatch.plan(at(7, 1), "next_slide").kind == "noop")
    check("dispatch: unknown position falls back to native transport",
        Dispatch.plan({ model = model, playlistUuid = PL,
                        controlEnabled = true }, "next_slide").path
            == "/v1/presentation/active/next/trigger")

    local np = Dispatch.plan(ctx, "next_pres")
    check("dispatch: next_pres skips the header to P=5",
        np.kind == "http" and np.path == "/v1/playlist/PL-UUID/4/trigger",
        tostring(np.path))
    check("dispatch: prev_pres at first presentation no-ops",
        Dispatch.plan(ctx, "prev_pres").kind == "noop")
    local fromEnd = { model = model, playlistUuid = PL,
                      currentP = 7, controlEnabled = true }
    check("dispatch: next_pres at last presentation no-ops",
        Dispatch.plan(fromEnd, "next_pres").kind == "noop")
    check("dispatch: prev_pres from the end lands on P=5",
        Dispatch.plan(fromEnd, "prev_pres").path
            == "/v1/playlist/PL-UUID/4/trigger")
    local noCurrent = { model = model, playlistUuid = PL,
                        controlEnabled = true }
    check("dispatch: next_pres with unknown position enters at P=3",
        Dispatch.plan(noCurrent, "next_pres").path
            == "/v1/playlist/PL-UUID/2/trigger")

    -- goto: slides, presentation markers, non-actionable markers
    local g = Dispatch.plan(ctx, "goto", "3.02")
    check("dispatch: goto slide uses 0-based expanded index",
        g.path == "/v1/presentation/AE39E643-F347-4447-B592-8AEF9E027545/1/trigger",
        tostring(g.path))
    check("dispatch: goto presentation marker jumps to first slide",
        Dispatch.plan(ctx, "goto", "3").path
            == "/v1/playlist/PL-UUID/2/trigger")
    check("dispatch: goto header marker is non-actionable",
        Dispatch.plan(ctx, "goto", "2").kind == "noop")
    check("dispatch: goto unknown cue no-ops",
        Dispatch.plan(ctx, "goto", "9.99").kind == "noop")
    check("dispatch: unknown action reported",
        Dispatch.plan(ctx, "explode").kind == "unknown")

    -- No playlist uuid: falls back to the direct presentation form
    local noPl = { model = model, currentP = 3, controlEnabled = true }
    check("dispatch: jump falls back to presentation trigger",
        Dispatch.plan(noPl, "next_pres").path:find("^/v1/presentation/") ~= nil)
end

-- ========================= Seq (live sync: sequence materializer) =========================

do
    local Cues, Seq = plugin.Cues, plugin.Seq

    local rows = Model.buildRows(Json.decode([[{
        "items": [
            {"id": {"uuid": "H-1", "name": "Pre-Service"}, "type": "header"},
            {"id": {"uuid": "I-1", "name": "Opener"},
             "type": "presentation",
             "presentation_info": {"presentation_uuid": "P-1"}}
        ]
    }]]))
    local details = { count = 2, groups = { "Verse", "" }, slides = {
        { group = "Verse", label = "", text = 'He said "follow me"\nsecond line' },
        { group = "", label = "", text = "" },
    } }
    local model = Cues.build(rows, { [rows[2].countKey] = details })

    local captured = {}
    local steps = 0
    local n = Seq.materialize(function(c) captured[#captured + 1] = c end,
        model, 'August "Live"', function() steps = steps + 1 end)

    check("seq: returns cue count and steps once per cue",
        n == 4 and steps == 4, n .. "/" .. steps)
    check("seq: starts with a delete of the reserved slot",
        captured[1] == "Delete Sequence 9001 /NoConfirm")
    check("seq: stores marker and slide cues in order",
        captured[2] == "Store Sequence 9001 Cue 1 /NoConfirm"
        and captured[4]:find('Label Sequence 9001 Cue 1 "Pre%-Service"') ~= nil)
    check("seq: sequence title labeled after first store, quotes sanitized",
        captured[3] == 'Label Sequence 9001 "August \'Live\'"', captured[3])

    local all = table.concat(captured, "\n")
    check("seq: slide note set with quotes and newlines sanitized",
        all:find("Set Sequence 9001 Cue 2.01 Property \"Note\" "
            .. "\"He said 'follow me' / second line\"", 1, true) ~= nil, all)
    check("seq: no cue ever gets a Command (PQ-01 corollary)",
        all:find('Property "Command"', 1, true) == nil)
    check("seq: empty note is not set",
        all:find('Cue 2.02 Property "Note"', 1, true) == nil)

    captured = {}
    Seq.highlight(function(c) captured[#captured + 1] = c end, "2.01")
    check("seq: highlight drives the sequence directly (no executor)",
        captured[1] == "Goto Sequence 9001 Cue 2.01 /NoConfirm")

    -- ---- appearance coloring: header background, song foreground ----
    -- Header row (marker cue) carries a background color; a song slide cue
    -- carries a group foreground color.
    local colorRows = Model.buildRows(Json.decode([[{
        "items": [
            {"id": {"uuid": "H", "name": "Set 1"}, "type": "header",
             "header_color": {"red": 1.0, "green": 0.0, "blue": 0.0, "alpha": 1.0}},
            {"id": {"uuid": "S", "name": "Song"}, "type": "presentation",
             "presentation_info": {"presentation_uuid": "P"}}
        ]
    }]]))
    local colorDetails = { count = 1, groups = { "Verse" }, slides = {
        { group = "Verse", label = "", text = "line",
          color = { r = 0.0, g = 0.5, b = 1.0, a = 1.0 } },
    } }
    local colorModel = Cues.build(colorRows, { [colorRows[2].countKey] = colorDetails })
    check("cues: header marker carries a background color",
        colorModel.byNum["1"].bgColor ~= nil
        and colorModel.byNum["1"].bgColor.r == 1.0)
    check("cues: slide cue carries the group foreground color",
        colorModel.byNum["2.01"].fgColor ~= nil
        and colorModel.byNum["2.01"].fgColor.b == 1.0)
    check("model: presentationDetails captures group color",
        colorDetails.slides[1].color.g == 0.5)

    local capA = {}
    local alloc = Seq.newAppearances()
    Seq.materialize(function(c) capA[#capA + 1] = c end,
        colorModel, "Svc", nil, alloc)
    local allA = table.concat(capA, "\n")
    -- Header row: background from the header color, opacity capped (0.6->153)
    check("seq: header background appearance stored at capped alpha",
        allA:find('Store Appearance 9001 /NoConfirm', 1, true) ~= nil
        and allA:find('Set Appearance 9001 Property "BackR" "255" '
            .. 'Property "BackG" "0" Property "BackB" "0" '
            .. 'Property "BackAlpha" "153"', 1, true) ~= nil, allA)
    check("seq: header appearance assigned to its marker cue",
        allA:find("Assign Appearance 9001 At Sequence 9001 Cue 1", 1, true) ~= nil)
    -- Bright header (yellow) is dimmed further for text contrast: luma 0.886,
    -- alpha = 0.32/0.886 = 0.361 -> 92, below the red header's capped 153.
    local yellowRows = Model.buildRows(Json.decode([[{
        "items": [
            {"id": {"uuid": "Y", "name": "Bright"}, "type": "header",
             "header_color": {"red": 1.0, "green": 1.0, "blue": 0.0, "alpha": 1.0}}
        ]
    }]]))
    local capY = {}
    Seq.materialize(function(c) capY[#capY + 1] = c end,
        Cues.build(yellowRows, {}), "Svc", nil, Seq.newAppearances())
    check("seq: bright header opacity scaled down by luminance",
        table.concat(capY, "\n"):find('Property "BackR" "255" '
            .. 'Property "BackG" "255" Property "BackB" "0" '
            .. 'Property "BackAlpha" "92"', 1, true) ~= nil,
        table.concat(capY, "\n"))
    -- Song slide row: group color as a light background (SONG_ALPHA 0.35->89)
    check("seq: song slide gets a light group-color background",
        allA:find('Set Appearance 9002 Property "BackR" "0" '
            .. 'Property "BackG" "128" Property "BackB" "255" '
            .. 'Property "BackAlpha" "89"', 1, true) ~= nil
        and allA:find("Assign Appearance 9002 At Sequence 9001 Cue 2.01",
            1, true) ~= nil, allA)

    -- Caching: reusing the same allocator across a rebuild re-Stores nothing
    -- but still re-assigns per cue.
    local capC = {}
    Seq.materialize(function(c) capC[#capC + 1] = c end,
        colorModel, "Svc", nil, alloc)
    local allC = table.concat(capC, "\n")
    check("seq: cached colors are not re-stored on rebuild (NFR-03)",
        allC:find("Store Appearance", 1, true) == nil
        and allC:find("Assign Appearance 9001 At Sequence 9001 Cue 1",
            1, true) ~= nil
        and allC:find("Assign Appearance 9002 At Sequence 9001 Cue 2.01",
            1, true) ~= nil)

    -- SONG_ALPHA = nil leaves song rows uncolored (headers still colored)
    Seq.SONG_ALPHA = nil
    local capD = {}
    Seq.materialize(function(c) capD[#capD + 1] = c end,
        colorModel, "Svc", nil, Seq.newAppearances())
    local allD = table.concat(capD, "\n")
    check("seq: SONG_ALPHA nil disables song tint, keeps header",
        allD:find("Assign Appearance 9001 At Sequence 9001 Cue 1", 1, true) ~= nil
        and allD:find("Cue 2.01", 1, true) ~= nil
        and select(2, allD:gsub("Store Appearance", "")) == 1, allD)
    Seq.SONG_ALPHA = 0.35

    captured = {}
    Seq.off(function(c) captured[#captured + 1] = c end)
    check("seq: off releases the sequence",
        captured[1] == "Off Sequence 9001 /NoConfirm")
end

-- ========================= Http streaming (live sync, PQ-07) =========================
-- Incremental chunked parser + non-blocking stream state machine, as pushed
-- by ProPresenter's ?chunked=true status endpoints.

do
    local HEAD = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nVary: Origin\r\n\r\n"
    local function chunk(body)
        return string.format("%x\r\n%s\r\n", #body, body)
    end

    local p = Http.streamParserNew()
    local out = Http.streamParserFeed(p, HEAD .. chunk('{"a":1}'))
    check("stream: header + chunk in one feed",
        out ~= nil and #out == 1 and out[1] == '{"a":1}')

    out = Http.streamParserFeed(p, chunk('{"b":2}') .. chunk('{"c":3}'))
    check("stream: multiple chunks per feed",
        out ~= nil and #out == 2 and out[1] == '{"b":2}' and out[2] == '{"c":3}')

    -- Split at every byte boundary: no split may lose or corrupt a body
    local payload = chunk('{"idx":12}') .. chunk('{"idx":13}')
    local splitOk = true
    for cut = 1, #payload - 1 do
        local sp = Http.streamParserNew()
        local got = {}
        for _, piece in ipairs({ HEAD, payload:sub(1, cut), payload:sub(cut + 1) }) do
            local bodies = Http.streamParserFeed(sp, piece)
            if not bodies then
                splitOk = false
                break
            end
            for _, b in ipairs(bodies) do
                got[#got + 1] = b
            end
        end
        if not (#got == 2 and got[1] == '{"idx":12}' and got[2] == '{"idx":13}') then
            splitOk = false
        end
    end
    check("stream: survives a split at any byte boundary", splitOk)

    local bad = Http.streamParserNew()
    local _, err = Http.streamParserFeed(bad,
        "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n")
    check("stream: non-200 rejected", err == "HTTP 404", tostring(err))

    local notChunked = Http.streamParserNew()
    local _, err2 = Http.streamParserFeed(notChunked,
        "HTTP/1.1 200 OK\r\nContent-Length: 7\r\n\r\n{\"a\":1}")
    check("stream: non-chunked rejected", err2 == "not a chunked stream")

    local ended = Http.streamParserNew()
    local _, err3 = Http.streamParserFeed(ended, HEAD .. "0\r\n\r\n")
    check("stream: server end-of-stream detected",
        err3 == "stream ended by server")

    local garbage = Http.streamParserNew()
    local _, err4 = Http.streamParserFeed(garbage, HEAD .. "zz-not-hex\r\n")
    check("stream: malformed framing detected",
        err4 == "malformed chunk framing")

    -- streamTick state machine against a scripted fake socket
    local function fakeSocketLib(receives)
        local now = 0
        local tcp = {
            settimeout = function() end,
            connect = function() return 1 end,
            send = function(_, req, from) return #req end,
            receive = function()
                local nextItem = table.remove(receives, 1)
                    or { nil, "timeout", "" }
                return nextItem[1], nextItem[2], nextItem[3]
            end,
            close = function() end,
        }
        return {
            tcp = function() return tcp end,
            gettime = function() now = now + 0.01; return now end,
            select = function() return nil, {} end,
        }
    end

    local lib = fakeSocketLib({
        { HEAD .. chunk('{"idx":1}'), nil, nil },
        { nil, "timeout", chunk('{"idx":2}') },
        { nil, "timeout", "" },
    })
    local stream = Http.streamOpen(lib, "10.0.0.1", 1025, "/v1/x?chunked=true")
    local bodies = Http.streamTick(stream)
    check("stream tick: connect+send+read in one pass",
        bodies ~= nil and #bodies == 2 and bodies[1] == '{"idx":1}'
        and bodies[2] == '{"idx":2}' and stream.phase == "reading",
        bodies and (#bodies .. " " .. tostring(stream.phase)) or "nil")

    local quiet = Http.streamTick(stream)
    check("stream tick: quiet tick returns empty, no error",
        quiet ~= nil and #quiet == 0)

    local libClosed = fakeSocketLib({ { nil, "closed", "" } })
    local dying = Http.streamOpen(libClosed, "10.0.0.1", 1025, "/v1/x")
    local _, derr = Http.streamTick(dying)
    check("stream tick: peer close surfaces as error", derr == "stream closed")
end

-- ========================= App live sync (engine wiring) =========================
-- Unit-level versions of TC-I01/I02/I03/I06: fingerprint-driven rebuild,
-- emit-on-change highlight, stale-item guard, control action execution.

do
    local App, Cues, Dispatch = plugin.App, plugin.Cues, plugin.Dispatch

    check("sync: control mode defaults to monitor outside MA3",
        App.readControlMode() == false)

    local function freshState()
        local state = App.new(nil)
        state.playlistUuid = "PL-UUID"
        state.playlistName = "Test Service"
        state.rows = Model.buildRows(fixture("playlist_items.json"))
        state.detailsByKey = {}
        for _, row in ipairs(state.rows) do
            if row.countKey and not state.detailsByKey[row.countKey] then
                if row.presUuid == "AE39E643-F347-4447-B592-8AEF9E027545" then
                    state.detailsByKey[row.countKey] = Model.presentationDetails(
                        fixture("presentation_3slides.json"))
                else
                    state.detailsByKey[row.countKey] =
                        { count = 1, groups = { "" },
                          slides = { { group = "", label = "", text = "" } } }
                end
            end
        end
        state.activeItemUuid = state.rows[3].itemUuid
        return state
    end

    local state = freshState()
    local captured = {}
    local exec = function(c) captured[#captured + 1] = c end
    local live = { presUuid = state.rows[3].presUuid, slideIndex = 0 }

    App.syncTick(state, exec, live)
    check("sync: first tick materializes then highlights",
        captured[1] == "Delete Sequence 9001 /NoConfirm"
        and captured[#captured] == "Goto Sequence 9001 Cue 3.01 /NoConfirm",
        tostring(captured[#captured]))

    local before = #captured
    App.syncTick(state, exec, live)
    check("sync: unchanged status emits nothing (debounce)",
        #captured == before)

    App.syncTick(state, exec,
        { presUuid = state.rows[3].presUuid, slideIndex = 1 })
    check("sync: slide change emits exactly one Goto",
        #captured == before + 1
        and captured[#captured] == "Goto Sequence 9001 Cue 3.02 /NoConfirm")

    -- Stale active item: stream already shows another presentation
    App.syncTick(state, exec,
        { presUuid = state.rows[5].presUuid, slideIndex = 0 })
    check("sync: stale active item yields to live presentation",
        captured[#captured] == "Goto Sequence 9001 Cue 5.01 /NoConfirm",
        tostring(captured[#captured]))

    -- Slide-count change (in-place edit) triggers rebuild + re-highlight
    state.activeItemUuid = state.rows[3].itemUuid
    state.detailsByKey[state.rows[3].countKey] =
        { count = 4, groups = {}, slides = {} }
    before = #captured
    App.syncTick(state, exec, live)
    check("sync: fingerprint change rebuilds and restores the highlight",
        #captured > before + 1
        and captured[before + 1] == "Delete Sequence 9001 /NoConfirm"
        and captured[#captured] == "Goto Sequence 9001 Cue 3.01 /NoConfirm")

    -- Manual rebuild forces even with an unchanged fingerprint (FR-36)
    before = #captured
    state.rebuildRequested = true
    App.syncTick(state, exec, live)
    check("sync: manual rebuild forces a rematerialize",
        #captured > before
        and captured[before + 1] == "Delete Sequence 9001 /NoConfirm")

    -- Pending counts: no provisional build
    local pendingState = freshState()
    pendingState.countQueue = { { presUuid = "X", key = "X|" } }
    local pendingCaptured = {}
    App.syncTick(pendingState, function(c)
        pendingCaptured[#pendingCaptured + 1] = c
    end, live)
    check("sync: no build while counts still loading", #pendingCaptured == 0)

    -- ---- control actions (uservar-gated, HTTP stubbed) ----
    local store = {}
    _G.UserVars = function() return "uservars" end
    _G.GetVar = function(_, name) return store[name] end
    _G.SetVar = function(_, name, v) store[name] = v end

    local httpCalls = {}
    local realGet = Http.get
    Http.get = function(_, _, _, path)
        httpCalls[#httpCalls + 1] = path
        return 204, ""
    end

    captured = {}
    local fb = App.controlAction(state, exec, "next_slide")
    check("control: monitor-only blocks and does not call out",
        fb:find("monitor") ~= nil and #httpCalls == 0, fb)

    fb = App.controlAction(state, exec, "toggle_control")
    check("control: toggle enables, persists, restyles the macro",
        fb == "CONTROL ENABLED" and store.PPMA3CONTROL == "1"
        and captured[1] == 'Label Macro 9006 "CONTROL ON"', fb)

    -- lastHighlight is "3.01" from the sync tests above; next_slide is
    -- computed from that position (3.02 -> 0-based index 1)
    fb = App.controlAction(state, exec, "next_slide")
    check("control: enabled transport steps from the highlighted slide",
        fb == "next_slide sent" and httpCalls[1] ==
            "/v1/presentation/AE39E643-F347-4447-B592-8AEF9E027545/1/trigger",
        tostring(httpCalls[1]))

    fb = App.controlAction(state, exec, "goto", "3.02")
    check("control: goto uses the mapped trigger path",
        httpCalls[2] ==
            "/v1/presentation/AE39E643-F347-4447-B592-8AEF9E027545/1/trigger",
        tostring(httpCalls[2]))

    state.lastHighlight = "3.02"
    fb = App.controlAction(state, exec, "next_pres")
    check("control: next_pres derives position from the highlight",
        httpCalls[3] == "/v1/playlist/PL-UUID/4/trigger",
        tostring(httpCalls[3]))

    fb = App.controlAction(state, exec, "rebuild")
    check("control: rebuild schedules for the engine",
        fb == "rebuild scheduled" and state.rebuildRequested == true)

    _G.PPMA3_STOP = false
    fb = App.controlAction(state, exec, "stop")
    check("control: stop raises the engine stop flag",
        fb == "engine stopping" and _G.PPMA3_STOP == true)
    _G.PPMA3_STOP = nil

    -- Failed outbound call surfaces as feedback, never raises
    Http.get = function() return nil, "connection refused" end
    fb = App.controlAction(state, exec, "next_slide")
    check("control: outbound failure becomes feedback",
        fb:find("failed") ~= nil and fb:find("refused") ~= nil, fb)
    Http.get = realGet

    -- ---- macro installation ----
    captured = {}
    fb = App.installMacros(exec)
    check("control: install creates the labeled control macros",
        fb == "macros 9001..9007 installed" and #captured == 28
        and captured[2] == 'Label Macro 9001 "PP NextSlide"', fb)
    check("control: macro lines call PPControl with nested quotes",
        captured[4] ==
            "Set Macro 9001.1 Property \"Command\" 'Plugin \"PPControl\" \"next_slide\"'",
        captured[4])
    check("control: stop macro is installed at 9007",
        captured[25] == 'Store Macro 9007 /NoConfirm'
        and captured[26] == 'Label Macro 9007 "PP Stop"', captured[26])
end

-- ========================= Ui headless (window-independent engine) =========================

do
    local Ui = plugin.Ui
    local h = Ui.headless()
    check("ui: headless reports alive so the loop keeps running",
        Ui.isAlive(h) == true)
    local ok = pcall(function()
        Ui.setTitle(h, "x")
        Ui.setStatus(h, "y")
        Ui.buildTable(h, { { kind = "header", name = "H" } })
        Ui.updateDynamic(h, {}, nil, nil, {})
        Ui.destroy(h)
    end)
    check("ui: headless render calls are safe no-ops", ok)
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

-- ========================= Plugin XML descriptors (packaging pre-flight) =========================
-- An MA3 plugin silently fails to import when its .xml is not valid from
-- byte 0 - the <?xml declaration must be the very first bytes, with no UTF-8
-- BOM and no leading whitespace. The symptom only shows up later, on-console,
-- as "Illegal object" when a macro calls the plugin that never imported.
-- This guards every descriptor in src/ and probe/ and that each references a
-- Lua component file that exists.

do
    local function readBytes(path)
        local f = io.open(path, "rb")
        if not f then return nil end
        local c = f:read("*a"); f:close(); return c
    end

    local xmls = {}
    local ls = io.popen("ls src/*.xml probe/*.xml 2>/dev/null")
    if ls then
        for line in ls:lines() do xmls[#xmls + 1] = line end
        ls:close()
    end
    check("xml: descriptor files discovered", #xmls >= 2, "found " .. #xmls)

    for _, path in ipairs(xmls) do
        local raw = readBytes(path)
        check("xml: readable (" .. path .. ")", raw ~= nil)
        if raw then
            check("xml: no UTF-8 BOM (" .. path .. ")",
                raw:sub(1, 3) ~= "\239\187\191")
            check("xml: <?xml at byte 0, no leading whitespace (" .. path .. ")",
                raw:sub(1, 5) == "<?xml",
                "begins " .. string.format("%q", raw:sub(1, 8)))
            local dir = path:match("^(.*)/[^/]+$") or "."
            local fileName =
                raw:match('ComponentLua[^>]-FileName%s*=%s*"([^"]+)"')
            check("xml: names a Lua component (" .. path .. ")", fileName ~= nil)
            if fileName then
                check("xml: component file exists (" .. path .. " -> "
                    .. fileName .. ")",
                    readBytes(dir .. "/" .. fileName) ~= nil)
            end
        end
    end
end

-- ========================= Summary =========================

print(string.format("\n%d passed, %d failed", passed, failed))
os.exit(failed == 0 and 0 or 1)
