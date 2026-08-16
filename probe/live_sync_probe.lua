-- Live Sync Probe for grandMA3 2.3.2
-- Resolves the open questions PQ-01..PQ-06 and PQ-08 of live-sync-spec.md
-- before the live-sync enhancement is built. Everything it creates lives in
-- scratch pool slots (see constants below) and is removed by "cleanup".
--
-- It is argument-dispatched; running it with no argument prints the drill.
-- Typical session, from the command line (or by clicking the pool item and
-- then using the command line for the argument forms):
--
--   Plugin "LiveSyncProbe"                  -- prints these instructions
--   Plugin "LiveSyncProbe" "setup"          -- creates scratch seq/macro/exec
--   Plugin "LiveSyncProbe" "drive"          -- PQ-02/PQ-03: plugin-driven Goto
--   Plugin "LiveSyncProbe" "echo,3.01"      -- PQ-05: argument passing
--   (single-tap cue row 1.02 in the sheet)  -- PQ-01: prints TAPPED if it fires
--   Plugin "LiveSyncProbe" "macro"          -- PQ-04: runtime label/appearance
--   Plugin "LiveSyncProbe" "report"         -- summary MessageBox
--   Plugin "LiveSyncProbe" "cleanup"        -- removes all scratch objects
--
-- Run "setup" with an EMPTY programmer (press Clear twice) so the scratch
-- cues cannot capture fixture values.

local pluginName, componentName, signalTable, my_handle = select(1, ...)

-- Scratch pool slots: far away from both the lighting show and the reserved
-- live-sync slots (provisionally 9001+), so neither can collide.
local PROBE_SEQ = 8999
local PROBE_MACRO = 8999
local PROBE_APPEARANCE = 8999
local PROBE_PAGE = 100
local PROBE_EXEC = 101

-- Results persist across invocations (each Plugin call is a fresh run of
-- main); "report" summarizes everything recorded so far.
_G.LSPROBE = _G.LSPROBE or { results = {}, taps = 0 }
local S = _G.LSPROBE

local function record(name, ok, detail)
    local line = string.format("%-24s %s  %s", name,
        ok and "PASS" or "FAIL", detail or "")
    S.results[#S.results + 1] = line
    Printf("[LSProbe] %s", line)
end

-- Cmd wrapper: MA3's Cmd returns a result string; a Lua error means the
-- syntax was rejected outright. Both outcomes matter to the real builder.
local function exec(cmd)
    Printf("[LSProbe] cmd: %s", cmd)
    local ok, result = pcall(Cmd, cmd)
    return ok, tostring(result or "")
end

local function findSequence(no)
    local ok, seq = pcall(function()
        local pool = DataPool().Sequences
        for i = 1, pool:Count() do
            local child = pool:Ptr(i)
            if child and tonumber(child.No) == no then
                return child
            end
        end
    end)
    if ok then
        return seq
    end
    return nil
end

-- Describes the cues of the scratch sequence (existence evidence)
local function describeCues(seq)
    local parts = {}
    local ok = pcall(function()
        for i = 1, seq:Count() do
            local cue = seq:Ptr(i)
            if cue then
                parts[#parts + 1] = tostring(cue.Name)
            end
        end
    end)
    if not ok then
        return "?"
    end
    return table.concat(parts, ",")
end

-- ========================= setup =========================

local function actionSetup()
    Printf("[LSProbe] === setup: building scratch objects ===")

    -- Empty-cue creation (prerequisite for PQ-03). Try the command line
    -- first; if the sequence does not materialize, try the object API. The
    -- real sequence builder will use whichever of these works.
    local cueNumbers = { "1", "1.01", "1.02", "1.03", "1.997" }
    for _, num in ipairs(cueNumbers) do
        exec(string.format("Store Sequence %d Cue %s /NoConfirm", PROBE_SEQ, num))
    end
    local seq = findSequence(PROBE_SEQ)
    if not seq then
        local okAppend = pcall(function()
            local created = DataPool().Sequences:Acquire()
            created:Set("No", tostring(PROBE_SEQ))
        end)
        record("empty cue via Store", false,
            "Store did not create seq; Acquire fallback ok=" .. tostring(okAppend))
        seq = findSequence(PROBE_SEQ)
    else
        record("empty cue via Store", true, "cues: " .. describeCues(seq))
    end
    -- "1.997" existing as its own cue = 3-decimal granularity confirmed
    -- (needed for any scheme finer than 2 sub-decimal digits).
    if seq then
        local names = describeCues(seq)
        record("cue 0.001 granularity", names:find("1.997", 1, true) ~= nil,
            "cues: " .. names)
    end

    exec(string.format('Label Sequence %d "LSProbe"', PROBE_SEQ))
    exec(string.format('Label Sequence %d Cue 1 "HEADER MARKER"', PROBE_SEQ))
    exec(string.format('Label Sequence %d Cue 1.01 "Verse 1"', PROBE_SEQ))
    exec(string.format('Label Sequence %d Cue 1.02 "Chorus"', PROBE_SEQ))
    exec(string.format('Label Sequence %d Cue 1.03 "Bridge"', PROBE_SEQ))

    -- Cue Note (Show Notes surface). Quoting via the command line first.
    local okNote, r = exec(string.format(
        'Set Sequence %d Cue 1.01 Property "Note" "Amazing grace how sweet the sound"',
        PROBE_SEQ))
    record("cue Note via Set", okNote, r)

    -- Cue CMD carrying a plugin call with nested quotes (PQ-01 vehicle).
    -- Attempt 1: single-quoted outer string on the command line.
    local okCmd1 = exec(string.format(
        "Set Sequence %d Cue 1.02 Property \"Command\" 'Plugin \"LiveSyncProbe\" \"tapped,1.02\"'",
        PROBE_SEQ))
    -- Attempt 2: object API, immune to command-line quoting.
    local okCmd2 = false
    if seq then
        okCmd2 = pcall(function()
            for i = 1, seq:Count() do
                local cue = seq:Ptr(i)
                if cue and tostring(cue.Name):find("Chorus") then
                    cue:Set("Command", 'Plugin "LiveSyncProbe" "tapped,1.02"')
                end
            end
        end)
    end
    record("cue CMD settable", okCmd1 or okCmd2,
        string.format("cmdline=%s objectapi=%s", tostring(okCmd1), tostring(okCmd2)))

    -- Parked executor hosting the sequence (PQ-02/PQ-08 vehicle)
    local okAssign, ra = exec(string.format(
        "Assign Sequence %d At Page %d.%d", PROBE_SEQ, PROBE_PAGE, PROBE_EXEC))
    record("executor assignment", okAssign, ra)

    -- Macro for PQ-04 (runtime label/appearance mutation target)
    exec(string.format("Store Macro %d /NoConfirm", PROBE_MACRO))
    exec(string.format('Label Macro %d "MONITOR ONLY"', PROBE_MACRO))

    Printf("[LSProbe] === setup done. NOW, BY HAND: ===")
    Printf("[LSProbe] 1. Add Window > Common > Sequence Sheet; set it to Sequence %d.", PROBE_SEQ)
    Printf("[LSProbe] 2. In the sheet settings, enable Show Notes.")
    Printf("[LSProbe] 3. Store the screen as View 8999 (PQ-06), recall another view,")
    Printf("[LSProbe]    then recall View 8999: sheet + Show Notes must come back.")
    Printf("[LSProbe] 4. Run: Plugin \"LiveSyncProbe\" \"drive\"")
end

-- ========================= drive (PQ-02 / PQ-03 / PQ-08) =========================

local function actionDrive()
    Printf("[LSProbe] === drive: plugin-driven Goto sequence ===")
    Printf("[LSProbe] WATCH the Sequence Sheet: the green active-cue frame")
    Printf("[LSProbe] should land on 1.01, 1.02, 1.03, 1.997 in ~2 s steps,")
    Printf("[LSProbe] and the sheet should auto-scroll if the cue is off-screen.")
    Printf("[LSProbe] WATCH the stage/output: nothing may change (PQ-03).")

    local allOk = true
    for _, num in ipairs({ "1.01", "1.02", "1.03", "1.997" }) do
        local ok, r = exec(string.format(
            "Goto Sequence %d Cue %s /NoConfirm", PROBE_SEQ, num))
        if not ok then
            allOk = false
            record("goto cue " .. num, false, r)
        end
        coroutine.yield(2)
    end
    record("driven Goto accepted", allOk,
        "green frame + autoscroll + silent output are the visual PASS criteria")
    Printf("[LSProbe] Note: cue 1.02 carries the CMD; if TAPPED printed during")
    Printf("[LSProbe] this drive, the CMD fires on Goto (expected, and output-safe).")
    Printf("[LSProbe] PQ-08 check: press Off on page %d exec %d (or Off Off),",
        PROBE_PAGE, PROBE_EXEC)
    Printf("[LSProbe] then run drive again - does the highlight recover?")
end

-- ========================= colors: cue appearance discovery =========================
-- Header rows want a background tint (BackR/G/B/BackAlpha - already confirmed
-- to color Num/Part/Name). Song slide cues want a FOREGROUND (the "rectangle"
-- / text color) from the group color, and the property name for that is not
-- yet known. This creates one appearance per candidate foreground property
-- set, assigns each to a different scratch cue, and asks which one colored
-- the rectangle. Requires a prior "setup" (needs cues 1.01/1.02/1.03/1.997).

-- Scratch appearance slots for the probe (away from the plugin's 9001+ range)
local COLOR_APP_BG = 8990
local FG_CANDIDATES = {
    { cue = "1.01", slot = 8991, props = { "ForeR", "ForeG", "ForeB" } },
    { cue = "1.02", slot = 8992, props = { "R", "G", "B" } },
    { cue = "1.03", slot = 8993, props = { "MarkerR", "MarkerG", "MarkerB" } },
    { cue = "1.997", slot = 8994, props = { "ColorR", "ColorG", "ColorB" } },
}

local function actionColors()
    Printf("[LSProbe] === colors: appearance discovery ===")
    -- Background reference on the header marker cue (should tint the row)
    exec(string.format("Store Appearance %d /NoConfirm", COLOR_APP_BG))
    exec(string.format('Label Appearance %d "LSProbe BG"', COLOR_APP_BG))
    exec(string.format('Set Appearance %d Property "BackR" "200" '
        .. 'Property "BackG" "40" Property "BackB" "40" '
        .. 'Property "BackAlpha" "255"', COLOR_APP_BG))
    local okBg = exec(string.format(
        "Assign Appearance %d At Sequence %d Cue 1", COLOR_APP_BG, PROBE_SEQ))
    record("cue background (BackR/G/B)", okBg,
        "cue 1 row (Num/Part/Name) should tint red")

    -- Foreground candidates, one per cue
    for _, c in ipairs(FG_CANDIDATES) do
        exec(string.format("Store Appearance %d /NoConfirm", c.slot))
        exec(string.format('Label Appearance %d "LSProbe %s"',
            c.slot, c.props[1]))
        local sets = {}
        local vals = { 40, 220, 90 }
        for i, p in ipairs(c.props) do
            sets[#sets + 1] = string.format('Property "%s" "%d"', p, vals[i])
        end
        local okSet = exec(string.format("Set Appearance %d %s",
            c.slot, table.concat(sets, " ")))
        exec(string.format("Assign Appearance %d At Sequence %d Cue %s",
            c.slot, PROBE_SEQ, c.cue))
        record("fg candidate " .. c.props[1], okSet,
            string.format("cue %s <- %s", c.cue, table.concat(c.props, "/")))
    end
    Printf("[LSProbe] LOOK at the Sequence Sheet cues 1.01/1.02/1.03/1.997:")
    Printf("[LSProbe] whichever cue's FOREGROUND (rectangle / text) turned")
    Printf("[LSProbe] green names the property set to use. Report which cue.")
    Printf("[LSProbe]   1.01=ForeR/G/B  1.02=R/G/B  1.03=MarkerR/G/B  1.997=ColorR/G/B")
end

-- ========================= macro (PQ-04) =========================

local function actionMacro()
    local okLabel, r1 = exec(string.format(
        'Label Macro %d "CONTROL ON"', PROBE_MACRO))
    record("macro relabel at runtime", okLabel, r1)

    exec(string.format("Store Appearance %d /NoConfirm", PROBE_APPEARANCE))
    exec(string.format('Label Appearance %d "LSProbeGreen"', PROBE_APPEARANCE))
    exec(string.format(
        'Set Appearance %d Property "BackR" "0" Property "BackG" "180" Property "BackB" "0"',
        PROBE_APPEARANCE))
    local okApp, r2 = exec(string.format(
        "Assign Appearance %d At Macro %d", PROBE_APPEARANCE, PROBE_MACRO))
    record("macro appearance assign", okApp, r2)
    Printf("[LSProbe] LOOK at macro pool slot %d: label \"CONTROL ON\" and a", PROBE_MACRO)
    Printf("[LSProbe] green tile are the visual PASS criteria for PQ-04.")
end

-- ========================= cleanup / report =========================

local function actionCleanup()
    exec(string.format("Off Page %d.%d /NoConfirm", PROBE_PAGE, PROBE_EXEC))
    exec(string.format("Delete Page %d.%d /NoConfirm", PROBE_PAGE, PROBE_EXEC))
    exec(string.format("Delete Sequence %d /NoConfirm", PROBE_SEQ))
    exec(string.format("Delete Macro %d /NoConfirm", PROBE_MACRO))
    exec(string.format("Delete Appearance %d /NoConfirm", PROBE_APPEARANCE))
    exec(string.format("Delete Appearance %d /NoConfirm", COLOR_APP_BG))
    for _, c in ipairs(FG_CANDIDATES) do
        exec(string.format("Delete Appearance %d /NoConfirm", c.slot))
    end
    exec("Delete View 8999 /NoConfirm")
    Printf("[LSProbe] cleanup issued for seq/macro/appearance/view 8999 and page %d.%d",
        PROBE_PAGE, PROBE_EXEC)
end

local function actionReport()
    local summary = (#S.results > 0)
        and table.concat(S.results, "\n") or "no results recorded yet"
    summary = summary .. string.format("\n\ntap events recorded: %d", S.taps)
    Printf("[LSProbe] === report ===")
    for _, line in ipairs(S.results) do
        Printf("[LSProbe] %s", line)
    end
    pcall(MessageBox, {
        title = "Live Sync Probe Results",
        message = summary,
        commands = { { value = 1, name = "OK" } },
    })
end

local function actionHelp()
    Printf("[LSProbe] Live sync probe - resolves PQ-01..PQ-06/PQ-08. Actions:")
    Printf("[LSProbe]   setup    build scratch seq %d + exec %d.%d + macro %d",
        PROBE_SEQ, PROBE_PAGE, PROBE_EXEC, PROBE_MACRO)
    Printf("[LSProbe]   drive    step the active cue by plugin Goto (PQ-02/03)")
    Printf("[LSProbe]   echo,x   show how arguments arrive (PQ-05)")
    Printf("[LSProbe]   macro    runtime label/appearance change (PQ-04)")
    Printf("[LSProbe]   colors   discover the cue foreground color property")
    Printf("[LSProbe]   report   MessageBox summary of all recorded results")
    Printf("[LSProbe]   cleanup  delete every scratch object")
    Printf("[LSProbe] PQ-01: after setup+drive, single-tap the cue 1.02 row in")
    Printf("[LSProbe] the Sequence Sheet. If \"TAPPED\" prints, taps fire the CMD.")
    Printf("[LSProbe] PQ-06: store/recall the sheet in View 8999 (see setup notes).")
end

-- ========================= entry point =========================

-- PQ-05 hinges on this signature: Plugin "LiveSyncProbe" "action,value"
-- is expected to arrive here as main(displayHandle, argument).
local function main(display, argument)
    local arg = (type(argument) == "string") and argument or ""
    local action, value = arg:match("^([^,]*),?(.*)$")
    action = action or ""

    if action == "setup" then
        actionSetup()
    elseif action == "drive" then
        actionDrive()
    elseif action == "tapped" then
        S.taps = S.taps + 1
        record("tap/CMD fired (PQ-01)", true,
            string.format("cue %s, event #%d", value, S.taps))
        Printf("[LSProbe] *** TAPPED: cue %s (event #%d) ***", value, S.taps)
    elseif action == "echo" then
        record("argument passing (PQ-05)", true, string.format(
            "display=%s argument=%q value=%q",
            type(display), arg, value))
    elseif action == "macro" then
        actionMacro()
    elseif action == "colors" then
        actionColors()
    elseif action == "report" then
        actionReport()
    elseif action == "cleanup" then
        actionCleanup()
    else
        if arg ~= "" and action ~= "help" then
            -- Unknown action is still useful PQ-05 evidence
            record("argument passing (PQ-05)", true,
                string.format("unknown action %q (argument=%q)", action, arg))
        end
        actionHelp()
    end
end

return main
