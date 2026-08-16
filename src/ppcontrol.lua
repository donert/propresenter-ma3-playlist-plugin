-- PPControl: control surface dispatcher for the ProPresenter live-sync
-- plugin (live-sync-spec.md 5.6-5.8). Deliberately a thin shim: all logic,
-- state, and networking live in the engine (propresenter_playlist.lua),
-- which publishes its entry point as _G.PPMA3_CONTROL while running - both
-- plugins share the console's Lua VM.
--
-- Usage (macros are created by the "install" action):
--   Plugin "PPControl" "next_slide" | "prev_slide"
--   Plugin "PPControl" "next_pres"  | "prev_pres"
--   Plugin "PPControl" "goto,3.02"
--   Plugin "PPControl" "rebuild"
--   Plugin "PPControl" "toggle_control"
--   Plugin "PPControl" "install"

local pluginName, componentName, signalTable, my_handle = select(1, ...)

local function trim(s)
    return (tostring(s):match("^%s*(.-)%s*$"))
end

local function main(display, argument)
    -- Arguments may arrive with stray whitespace (probe PQ-05 finding:
    -- an embedded tab was observed) - trim every token.
    local raw = (type(argument) == "string") and trim(argument) or ""
    local action, value = raw:match("^([^,]*),?(.*)$")
    action = trim(action or "")
    value = trim(value or "")
    if value == "" then
        value = nil
    end

    if action == "" or action == "help" then
        Printf('PPControl: usage  Plugin "PPControl" "<action>[,value]"')
        Printf("PPControl: next_slide prev_slide next_pres prev_pres")
        Printf("PPControl: goto,P.S  rebuild  toggle_control  install")
        return
    end

    local control = _G.PPMA3_CONTROL
    if type(control) ~= "function" then
        Printf("PPControl: engine not running - start the ProPresenter "
            .. "playlist plugin first")
        return
    end

    local ok, feedback = pcall(control, action, value)
    if ok then
        Printf("PPControl: %s", tostring(feedback))
    else
        ErrPrintf("PPControl: error: %s", tostring(feedback))
    end
end

return main
