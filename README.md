# ProPresenter Playlist for grandMA3

A grandMA3 Lua plugin that shows the active [ProPresenter](https://renewedvision.com/propresenter/)
playlist in a window on the console, live-updated as the ProPresenter operator
works:

```
┌─ Sunday Morning Service ──────────────────────────────── X ─┐
│    │ Worship Set Opener                    │      │      │
│    │ ── Sermon ──                          │      │      │
│  > │ Main Message                          │  2   │  14  │
│    │ Closing Song                          │      │  6   │
│─────────────────────────────────────────────────────────────│
│ Connected to 192.168.0.210:1025                             │
└─────────────────────────────────────────────────────────────┘
```

- **Column 1** — `>` marks the playlist item currently live
- **Column 2** — presentation name (headers shown as centered dividers)
- **Column 3** — current slide number (1-based), on the live row only
- **Column 4** — total slide count per presentation (arrangement-aware:
  repeated Verse/Chorus groups are counted as they will actually play)
- **Title bar** — name of the playlist
- **Status line** — connection state; goes `OFFLINE … retrying` with the
  reason if ProPresenter becomes unreachable, and recovers automatically

Communication failures are handled gracefully: the console UI never blocks
(all networking is non-blocking with cooperative yields), the last playlist
stays visible while offline, and polling backs off to a 5-second retry until
ProPresenter answers again.

## Requirements

- grandMA3 **v2.3.2** (console or onPC; developed and tested on onPC
  macOS, verified on onPC Wing XT/Windows)
- ProPresenter with the network API enabled (Preferences → Network) —
  developed against ProPresenter 21.3, API v1
- Network route from the console to the ProPresenter machine (default
  expected address `192.168.0.210:1025`, changeable in the plugin)

## Installation

1. Copy `src/propresenter_playlist.xml` and `src/propresenter_playlist.lua`
   into the grandMA3 plugin library folder:
   - **onPC macOS:** `~/MALightingTechnology/gma3_x.x.x/shared/resource/lib_plugins/`
   - **onPC Windows / Wing XT:** `C:\ProgramData\MALightingTechnology\gma3_x.x.x\shared\resource\lib_plugins\`
   - **Console:** copy both files to a USB stick under
     `gma3/lib_plugins/`, insert into the console
2. In MA3: open a **Plugins** pool window (Add Window → More → Plugins).
3. Edit an empty pool slot → **Import** → select **ProPresenterPlaylist**.
4. Click the pool item to start the plugin.

If the XML import is rejected (data-version mismatch on a future MA3
release): edit an empty plugin pool slot, add a Lua component, open the
editor, and paste the contents of `propresenter_playlist.lua` into it.

## Usage

- **Start:** click the plugin in the pool. The window opens on the focused
  display. Starting it again simply replaces the running instance — safe to
  spam.
- **Configure:** press **Setup** in the title bar and enter the ProPresenter
  IP and port. Settings are stored in user variables (`PPMA3HOST`,
  `PPMA3PORT`) and **saved with the show file**, so dev and production shows
  can point at different ProPresenter machines.
- **Close the window:** the X just hides the surface — the engine keeps
  running headlessly (still driving the live-sync sequence and control). See
  Live sync below. Re-click the plugin to bring the window back.
- **Stop the engine entirely:** `Plugin "PPControl" "stop"` (or the **PP
  Stop** macro).
- Tip: assign `Plugin "ProPresenterPlaylist"` to a macro/executor to start
  the engine / reopen the window from anywhere — you only need to do this
  once per session, not every time.

### Good to know

- The displayed playlist is ProPresenter's *active* playlist when reported,
  otherwise the playlist **focused in the sidebar**. With no playlist active
  or focused at all, the window shows the live presentation name with an
  empty table.
- On macOS, never point the plugin (or tests) at `127.0.0.1:1025` — Apple's
  FinderSync service listens there and swallows the connection. Use the
  machine's LAN IP.

## Live sync (in development)

The live-sync enhancement (see `live-sync-spec.md`) adds a view-resident
status-and-control surface: the engine mirrors the active playlist into a
native **flat sequence** (one cue per arrangement-expanded slide, header
marker cues between presentations) and drives the Sequence Sheet's active-cue
highlight from ProPresenter status — via a push stream when available
(sub-second), polling otherwise.

**Reserved grandMA3 objects** — configurable constants in the sources; make
sure these pool slots are free in your show file:

| Object | Pool slot | Where defined |
|--------|-----------|---------------|
| Sequence (phantom playlist) | **9001** | `Seq.POOL`, `src/propresenter_playlist.lua` |
| Macros (control surface) | **9001–9007** | `MACRO_BASE`, `src/propresenter_playlist.lua` |
| Appearances (cue colors) | **9001–9060** | `Seq.APPEARANCE_BASE/MAX`, `src/propresenter_playlist.lua` |
| User variables | `PPMA3HOST/PORT/OK/CONTROL` | saved with the show |

**Bring-up on the console:**

1. Import `src/ppcontrol.xml` + `ppcontrol.lua` as plugin **PPControl**
   (same procedure as the main plugin; both plugins must be present).
2. Run the main ProPresenter Playlist plugin — with a playlist active, it
   builds sequence 9001 automatically and keeps the active cue on the live
   slide.
3. Add Window → Common → **Sequence Sheet**, point it at sequence 9001,
   enable **Show Notes** (live slide text), and store the screen as a View.
4. Run `Plugin "PPControl" "install"` once to create the control macros
   (9001–9006), then place them on executors or the screen as desired.
5. Control is **monitor-only by default**. Toggle with macro 9006
   (`toggle_control`); the macro label and the peek window status line
   (`[MONITOR]`/`[CONTROL]`) show the current mode. In monitor-only mode all
   outbound control is suppressed.

The engine is a **headless data driver**: once started it keeps polling and
driving sequence 9001 and the highlight even with the peek window closed, so
the Status View works on its own. It stops only when you run
`Plugin "PPControl" "stop"` (the **PP Stop** macro, 9007), when superseded by
re-running the plugin, or at session end.

## Repository layout

| Path | Contents |
|------|----------|
| `src/` | The plugin (`.lua` + `.xml` import descriptor) |
| `docs/design.md` | Internal architecture, platform constraints, API semantics |
| `docs/test-strategy.md` | All test levels and the itemized test cases |
| `tests/` | Automated unit + integration tests, mock ProPresenter server |
| `test-assets/` | Canonical ProPresenter test playlist export + captured API fixtures |
| `probe/` | Sandbox probe plugin used to validate MA3 capabilities |
| `requirements.md` | Original project requirements |

## Running the tests

```sh
# Unit tests (desktop Lua 5.4, no network needed)
lua tests/unit_tests.lua

# Full engine against a mock ProPresenter (needs luasocket + python3)
luarocks install luasocket
bash tests/run_integration_mock.sh

# Full engine against a real ProPresenter
lua tests/integration_live.lua <propresenter-ip> 1025 5
```

See [docs/test-strategy.md](docs/test-strategy.md) for the complete strategy,
including the on-console manual checklist.

## License

[MIT](LICENSE)
