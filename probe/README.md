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

---

# Live Sync Probe

A second throwaway plugin (`live_sync_probe.xml` + `live_sync_probe.lua`)
that resolves the open questions **PQ-01..PQ-06 and PQ-08** of
`live-sync-spec.md` before the live-sync enhancement is built. (PQ-07, the
ProPresenter API questions, is covered off-console by `pp_api_probe.lua` —
see below.)

Everything it creates lives in scratch pool slots **8999** (sequence, macro,
appearance, view) and **page 100 exec 101**, and is removed by its `cleanup`
action. Install it the same way as the sandbox probe (see above).

## Session drill

Run with an **empty programmer** (Clear twice), then from the command line:

| Step | Command / action | Answers |
|------|------------------|---------|
| 1 | `Plugin "LiveSyncProbe" "setup"` | empty-cue creation, cue Note/CMD set, 3-decimal cue numbers, executor assignment |
| 2 | By hand: Sequence Sheet on seq 8999, Show Notes on, store View 8999, recall it | **PQ-06** (sheet + settings survive the view) |
| 3 | `Plugin "LiveSyncProbe" "drive"` | **PQ-02** (green frame + autoscroll from a plugin-driven Goto), **PQ-03** (no output change) |
| 4 | Single-tap the cue **1.02** row in the sheet | **PQ-01** — if `TAPPED` prints, a tap fires the cue CMD |
| 5 | Press Off on page 100 exec 101, run `drive` again | **PQ-08** — does the highlight recover after an operator Off? |
| 6 | `Plugin "LiveSyncProbe" "echo,3.01"` | **PQ-05** — how the argument string arrives |
| 7 | `Plugin "LiveSyncProbe" "macro"` | **PQ-04** — runtime macro relabel + appearance |
| 8 | `Plugin "LiveSyncProbe" "report"` | MessageBox with every recorded PASS/FAIL |
| 9 | `Plugin "LiveSyncProbe" "cleanup"` | removes all scratch objects |

Watch the stage output during step 3: **nothing may change** — that
observation is the PASS condition for PQ-03.

Report the `report` summary plus your visual observations (green frame?
autoscroll? tap fired? output silent? highlight recovered after Off?).
Results are recorded in `docs/design.md` and gate FR-22/FR-23 and the
highlight driver design.

---

# ProPresenter API Probe (desktop, PQ-07)

`pp_api_probe.lua` runs on a desktop Mac/PC (not on the console) against a
real ProPresenter, using the same Lua + LuaSocket toolchain as the test
suite. From the repo root:

```
lua probe/pp_api_probe.lua <propresenter-lan-ip> [port]            # read-only
lua probe/pp_api_probe.lua <propresenter-lan-ip> [port] --trigger  # + trigger tests
```

(The script finds LuaSocket in the luarocks tree by itself; if it reports
"LuaSocket not found", run `luarocks install luasocket` once.)

Read-only mode polls the status endpoints, watches `slide_index` while you
advance slides by hand (verify the index is arrangement-expanded), and holds
a chunked streaming request open to measure push-update latency (NFR-02).
`--trigger` additionally exercises the candidate trigger endpoints — **it
will change what ProPresenter displays**, so only use it against a test
playlist, never during a service.
