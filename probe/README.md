# Sandbox Probe

A throwaway plugin that validates the grandMA3 platform assumptions the real
ProPresenter playlist plugin depends on. Run it once in onPC before any real
plugin work; it takes about ten seconds.

## What it checks

| # | Check | Why it matters |
|---|-------|----------------|
| 1 | Lua version is 5.4 | Language features used by the plugin |
| 2 | `require("socket")` works | All ProPresenter communication rides on LuaSocket |
| 3 | Blocking HTTP GET to ProPresenter `/version` | End-to-end network path from MA3 to ProPresenter |
| 4 | Non-blocking receive returns instantly | The polling loop must never stall the console UI |
| 5 | `Timer()` exists / `coroutine.yield` works | The two candidate mechanisms for periodic polling |
| 6 | Built-in JSON module | Determines whether a decoder must be bundled (expected: absent) |
| 7 | `UserVars` set/get | IP/port settings are stored here so they persist with the show |
| 8 | Overlay window with a 4-column grid | The exact UI approach the real plugin will use |

## Before running

Edit the two lines at the top of `sandbox_probe.lua` if the ProPresenter
address differs (the Mac's LAN IP changes with DHCP):

```lua
local PP_HOST = "192.168.229.203"
local PP_PORT = 1025
```

> Do **not** use `127.0.0.1` on macOS — Apple's FinderSync process listens on
> `127.0.0.1:1025` and intercepts loopback connections before they reach
> ProPresenter. Use the machine's LAN IP.

## Installing in onPC

1. Copy `sandbox_probe.xml` and `sandbox_probe.lua` into the onPC plugin
   library folder:
   - macOS: `~/MALightingTechnology/gma3_x.x.x/shared/resource/lib_plugins/`
     (if that folder does not exist, use `.../gma3_library/datapools/plugins/`)
2. In onPC, open a Plugin pool window (Add Window > More > Plugins).
3. Edit an empty pool slot, choose **Import**, and select `SandboxProbe`.
4. Click the pool item to run it.

**Fallback if the XML import is rejected** (data-version mismatch): edit an
empty plugin pool slot, insert a new Lua component, open the editor, and paste
the entire contents of `sandbox_probe.lua`, then run it.

## Reading the results

A MessageBox pops up with PASS/FAIL per check, and the same lines are printed
to the Command Line History (System Monitor window). An overlay window titled
"Sandbox Probe - overlay works" should appear with a small 3x4 text table —
that window appearing is itself the pass condition for check 8.

Report back the full PASS/FAIL list (a photo/screenshot of the MessageBox is
fine). Any FAIL changes the plugin design, so the exact error text matters.
