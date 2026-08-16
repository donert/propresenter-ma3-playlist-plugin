# Design — ProPresenter Playlist Plugin for grandMA3

## Purpose

Show the active ProPresenter playlist inside a grandMA3 window so the lighting
operator can see, at a glance, which presentation is live, the current slide
number, and the slide totals — without looking at the ProPresenter machine.

## Platform constraints (verified on grandMA3 2.3.2 onPC)

These were established by the `probe/` sandbox plugin before implementation;
they drive every design decision below.

1. **Lua runs on the console's UI thread.** A blocking network call freezes
   the entire console. All socket work must be non-blocking, with
   `coroutine.yield(seconds)` handing control back to the console between
   slices (yield support confirmed by the probe).
2. **No official networking API**, but the runtime ships **LuaSocket 3.0-rc1**
   (`require("socket")`), giving raw TCP. HTTP is hand-rolled on top of it.
3. **Plugins cannot dock a custom window type inside a View.** The UI is a
   floating overlay built from the internal UI object model
   (`ScreenOverlay` → `BaseInput` → `TitleBar`/`UILayoutGrid`). This API is
   community-documented, not official, so it is version-sensitive; the exact
   element/property names used here are the ones validated on 2.3.2.
4. A built-in `json` module exists on 2.3.2, but the plugin bundles its own
   small decoder instead: the bundled one is deterministic across console
   versions and runs unmodified under desktop Lua, which is what makes the
   off-console test suite possible.

## ProPresenter API semantics (verified against ProPresenter 21.3)

The plugin polls the openapi v1 HTTP API (default port 1025):

| Endpoint | Used for |
|----------|----------|
| `/v1/playlist/active` | Which playlist/item is active (only for some trigger paths) |
| `/v1/playlist/focused` | Fallback playlist identity: what's selected in the sidebar |
| `/v1/playlist/{uuid}` | The item list (rows of the table) |
| `/v1/presentation/slide_index` | Live presentation UUID + current slide (0-based) |
| `/v1/presentation/{uuid}` | Slide total = sum of `groups[].slides` lengths |

Findings that shaped the logic:

- **`/v1/playlist/active` frequently returns nulls even while a presentation
  from a playlist is live** (observed on 21.3 whenever the presentation was
  not triggered via the playlist-active path). The plugin therefore resolves
  the playlist to display in order of preference: `playlist/active` →
  `playlist/focused` (the sidebar selection) → last-known playlist. The live
  row is marked from `playlist/active`'s item when reported, else by matching
  the live presentation UUID from `slide_index` against the rows; the focused
  *item* is deliberately ignored (it is just a selection, not "live").
- **`slide_index` is 0-based**; the display adds 1.
- Playlist items have three relevant types: `presentation`, `header`, and
  others (e.g. `placeholder`). Headers render as centered divider rows;
  non-presentation items show name only (no slide data). Everything is keyed
  by UUID, never by name.
- A playlist item's own UUID differs from the presentation it targets
  (`presentation_info.presentation_uuid`); slide counts must use the latter.
- **Arrangements change the slide count.** A playlist item may reference an
  arrangement (`presentation_info.arrangement_uuid`); the effective slide
  total is then the sum over the arrangement's group *sequence* (groups
  repeat: Verse, Chorus, Verse...), which is also how `slide_index` counts.
  Verified live: a song with 25 unique-group slides played as 43 slides under
  its arrangement. Counts are therefore cached per
  presentation+arrangement pair, not per presentation.
- **macOS loopback trap:** Apple's FinderSync listens on `127.0.0.1:1025`. A
  specific bind beats ProPresenter's wildcard `*:1025` bind, so loopback
  connections silently reach the wrong process. Always use the machine's LAN
  IP during same-machine development.

## Module structure

Everything lives in one file, `src/propresenter_playlist.lua`, so it imports
as a single plugin component. Internally it is five modules:

```
Json   pure  bundled JSON decoder (strict; null -> Json.null sentinel)
Http   pure+IO  parseResponse (pure) + non-blocking GET over LuaSocket
Model  pure  API JSON -> row/table state transformations
Ui     MA3   overlay window: build, rebuild table, per-poll dynamic update
App    logic polling state machine; config read/write (UserVars)
main   MA3   lifecycle: instance management, poll loop, error backoff
```

The file is **dual-mode**: inside MA3 (detected by the presence of `Printf`)
it returns the `main` entry point; under desktop Lua it returns the module
table so tests can exercise `Json`, `Http`, `Model`, and `App` directly, with
`Ui`'s functions swapped for a console renderer (the tests replace fields on
the same `Ui` table that `App` closes over).

## Non-blocking HTTP (`Http.get`)

Each request: non-blocking connect (repeatedly calling `connect()` until
"already connected", the standard LuaSocket pattern, with `select()` as a
fast-path check), incremental `send`, then read-until-close (the request
always sends `Connection: close`). The in-progress error string is
platform-dependent — macOS returns "Operation already in progress" while
Windows/Winsock returns "Invalid argument" (WSAEINVAL) — so the loop treats
any error except an explicit refusal as "still connecting" and lets the
deadline decide (found the hard way on the Wing XT). Every wait state yields for 20 ms; an
overall deadline (default 2 s) bounds the whole request. `parseResponse`
handles Content-Length, chunked transfer encoding, and close-delimited
bodies.

The console UI is therefore never blocked: with ProPresenter healthy a full
poll costs ~30–150 ms of mostly-yielded wall time; with ProPresenter dead the
request fails fast (connection refused) or at the 2 s deadline, all in yield
slices.

## Polling state machine (`App.tick`)

Every tick (0.5 s when healthy):

1. `GET /v1/playlist/active` — failure here marks the tick unhealthy.
2. `GET /v1/presentation/slide_index`.
3. If the playlist UUID changed (or first sight): `GET /v1/playlist/{uuid}`,
   rebuild rows. A fingerprint (concatenated item UUIDs + names) detects
   content changes cheaply and avoids UI rebuild churn.
4. **Slide-count queue:** newly seen presentation UUIDs are queued; one
   `GET /v1/presentation/{uuid}` is issued per tick, so a 30-item playlist
   spreads its lookups over 30 ticks instead of bursting. Results cache for
   the session (`countByPres`), so revisiting a playlist is instant.
5. Compute the active row (item UUID, falling back to presentation UUID
   match), update the four columns, title (active presentation name), and
   status line.

Failure handling: any communication error flips the plugin to offline —
status line shows the reason, the last table stays visible, and polling drops
to every 5 s until ProPresenter answers again. A `pcall` around the whole
tick guarantees an internal error can never take the console's Lua down; it
is logged (`ErrPrintf`) and the loop continues.

## The window (`Ui`)

```
BaseInput (700px wide, height tracks row count, min 400x160)
├── TitleBar
│   ├── TitleButton   "Setup" (opens IP/port dialogs)
│   └── CloseButton
├── UILayoutGrid      4 columns x N rows
│   └── UIObject cells (col 1 fixed 40, col 2 stretch, cols 3/4 fixed 110)
└── UIObject          status line (fixed 28px)
```

- Column 1: `>` on the active row (blank otherwise).
- Column 2: item name; headers centered.
- Column 3: current slide (1-based), active presentation row only.
- Column 4: slide total (arrangement-aware), appearing as counts load.
- Title bar text: playlist name (the live presentation is identified by the
  highlighted row; with no playlist known, the live presentation name).

Structural changes (different playlist/items) rebuild the grid; per-poll
changes only assign `Text` on existing cells.

**Header row colors:** ProPresenter reports `header_color` (RGBA floats) per
header item. MA3 UI elements' `BackColor` must reference a color *object* —
assigning an RGB string makes MA3 attempt (and log-spam) an object-address
lookup. The plugin therefore acquires a named color entry in
`Root().ColorTheme.ColorGroups.Global` per unique header color (cached for
the session, reused by name across runs, fixed 45% alpha for text
readability) and assigns the object handle.

## Lifecycle

- **Start / restart:** a global instance counter (`PPMA3_INSTANCE`) makes any
  new invocation supersede a running one — the old loop notices the token
  change on its next tick, and the old window is destroyed at startup. Users
  can simply click the plugin again; no stuck instances.
- **Window close vs. engine stop (live sync):** the engine is a headless data
  driver, so closing the window no longer stops it. When `Ui.isAlive` reports
  the window gone, the loop swaps in a headless UI stub (`Ui.headless()`,
  whose render calls are no-ops and which reports "alive") and keeps polling,
  rebuilding sequence 9001, driving the highlight, and serving `PPControl`.
  Re-running the plugin supersedes and reopens a window. A full stop is
  explicit: `Plugin "PPControl" "stop"` sets `_G.PPMA3_STOP`, which the loop
  honors by destroying the window, releasing the sequence (`Seq.off`), and
  clearing the control hook. The flag is reset at every start so a stale stop
  cannot kill a fresh engine.
- **Supersede must not clear shared globals** (bug fixed 2026-08-15): a
  superseding instance publishes `_G.PPMA3_CONTROL` / `_G.PPMA3_UI` *before*
  entering its loop, so by the time the older instance notices the token
  change those globals already belong to the new instance. The departing
  instance therefore returns without touching them; clearing them there
  nilled the just-published hook and produced spurious "engine not running"
  errors from `PPControl` after every window reopen. The control hook is
  published before `Ui.create` (window-create failure now falls back to
  headless rather than aborting), and is a plain function value closing over
  `state`, so even an unexpectedly terminated engine coroutine leaves control
  (transport/goto/toggle) working — only the live highlight updates stop.
- **Settings:** the Setup button sets a flag (UI callbacks must not do
  long-running work); the poll loop notices it, prompts via the official
  `TextInput` dialogs, saves to `UserVars` (`PPMA3HOST` / `PPMA3PORT` —
  persisted in the show file), and forces a reconnect + full reload.

## Known limitations

- The overlay floats; it cannot be docked into a stored View (MA3 plugin
  limitation). It survives view changes but not a session restart — run the
  plugin again (a macro can do this).
- No scrollbar: very long playlists (beyond ~24 rows at default sizing) clip;
  the window caps at 900 px tall.
- If nothing was ever triggered from a playlist since the plugin started,
  ProPresenter does not reveal which playlist is "current"; the window shows
  the live presentation name in the title with an empty table until the
  operator triggers from the playlist once.
- Announcement-layer playlists are ignored by design; the plugin tracks the
  presentation layer.

## Live-sync enhancement — probe findings

Outcomes of the `live-sync-spec.md` section 8 probes, recorded as they come
in. They gate the live-sync design branches.

### PQ-07 — ProPresenter API (resolved read-only 2026-08-14, ProPresenter 21.3)

Probe: `probe/pp_api_probe.lua` against the production Mac
(`192.168.229.203:1025`), live service playlist plus "I Will Follow"
(arranged song).

- **Status endpoints confirmed** exactly as already used by the peek engine:
  `/v1/playlist/active` (was populated in this run and can name a different
  playlist than `focused` — the existing active→focused→last-known resolution
  order stands), `/v1/playlist/focused`, `/v1/playlist/{uuid}`,
  `/v1/presentation/slide_index` (0-based).
- **`slide_index` is arrangement-expanded**: the index climbed monotonically
  to 34 on "I Will Follow" while advancing through repeated groups —
  consistent with the earlier 25-unique/43-played finding. `P.S` mapping can
  consume it directly (adding 1 for the 1-based `S`).
- **Chunked streaming works and answers NFR-02**:
  `GET /v1/presentation/slide_index?chunked=true` returns
  `Transfer-Encoding: chunked`, holds the connection open, and pushes **one
  complete JSON object per slide change** (same schema as the polled
  endpoint, ~93-byte chunks), sub-second from the keypress. Decision: the
  highlight driver consumes this stream (push latency) and falls back to the
  existing 0.5 s poll when the stream cannot be established; `Http` gains an
  incremental non-blocking stream reader for it.
- **Trigger endpoints confirmed** (second run, `--trigger`, 2026-08-14; all
  return HTTP 204, no body):
  - `/v1/presentation/{uuid}/{index}/trigger` — arbitrary jump to an
    expanded slide (0-based index). This is the `goto` call.
  - `/v1/presentation/active/next|previous/trigger` — slide transport within
    the live presentation; **status echo observed in ~127–175 ms**, so
    highlight follow-up after a console-driven action is well inside the
    NFR-02 bound.
  - `/v1/trigger/next|previous` — playlist-item transport (accepted; header
    behavior unverified, so the plugin computes presentation prev/next
    itself instead of relying on it).
  - Chosen mapping for `PPControl`: slide transport uses the native
    `active/next|previous` calls (headers can't get in the way — they are
    not slides in ProPresenter); presentation prev/next and `goto` are
    computed from the cue model and issued as
    `/v1/playlist/{playlistUuid}/{itemIndex}/trigger` (keeps the playlist
    item active; itemIndex = P-1) with
    `/v1/presentation/{uuid}/{index}/trigger` as the fallback form. The
    playlist-item form still needs one live verification (TC-M03).

### PQ-01..PQ-06, PQ-08 — grandMA3 mechanics (onPC run 2026-08-14)

Probe: `probe/live_sync_probe.lua` on onPC macOS 2.3.2.

- **PQ-01 FAIL — taps do not trigger.** Tapping a cue row in the Sequence
  Sheet selects but does not issue a `Goto`; the recorded tap/CMD events all
  came from driven `Goto`s (probe `drive` + a manual command-line goto).
  **Decision: FR-23 branch** — the Sequence Sheet is status-only; arbitrary
  jump lives in the control structure (macros / control UI) or stays with
  the ProPresenter operator. Relative transport is unaffected.
- **Corollary: slide cues carry NO CMD.** The probe proved a cue's Command
  fires on every driven `Goto` — with ProPresenter status driving `Goto`s
  continuously, any per-cue CMD would fire on each highlight move and loop
  back into `PPControl`. The builder therefore leaves the Command field
  empty everywhere.
- **Builder mechanics all confirmed:**
  - Empty cues created via `Store Sequence X Cue N /NoConfirm` (OffCue,
    CueZero, and the stored cues listed as expected).
  - **Three-decimal cue numbers work** (cue 1.997 stored) — headroom beyond
    the two-digit `P.S` scheme exists if ever needed.
  - `Label Sequence X Cue N "…"` and `Set … Property "Note" "…"` both work.
  - Cue Command settable via BOTH the command line and the object API
    (`cmdline=true objectapi=true`) — moot for cues (above) but available.
  - `Assign Sequence X At Page P.E` works; `Goto Sequence X Cue N
    /NoConfirm` accepted from the plugin (twice).
- **PQ-04 PASS** — runtime `Label Macro` and `Assign Appearance At Macro`
  both work: the control-mode indicator can restyle its macro live.
- **PQ-05 PASS** — `Plugin "LiveSyncProbe" "echo,3.01"` arrived as
  `main(displayHandle userdata, argument "echo,3.01")`, value parsed
  intact. One argument arrived with an embedded tab (`"setup\9"`), so the
  real `PPControl` parser trims whitespace around tokens.
- **PQ-02 PASS** — the Sequence Sheet's current-cue row visibly advanced
  (1.01 → 1.02 → 1.03 → 1.997) under plugin-driven `Goto Sequence … Cue …`.
  The "green frame" is theme-dependent styling; what matters — a driven
  Goto moves the native active-cue indication — is confirmed.
  *Auto-scroll is still unverified*: the 5-cue probe sequence was too short
  to scroll; verify during Phase 2 testing with a service-sized sequence.
- **PQ-03 PASS** — lighting output stayed completely silent through setup
  and both drives.
- **Executor finding**: the operator never located executor page 100, yet
  the highlight tracked anyway — the sheet follows the *sequence's* playback
  state, and `Goto Sequence` needs no visible executor. **Decision: the
  highlight driver drives the sequence directly; no parked executor is
  required.** (The `Assign … At Page` step reported OK and remains available
  as an optional protection, but the design no longer depends on it.) This
  also shrinks PQ-08: with nothing on a page to Off, the residual risk is an
  explicit `Off Sequence`, which the driver heals by re-issuing `Goto` on
  the next status update (verify in Phase 7).
- **PQ-06 pending** — Sequence Sheet + Show Notes recall from a stored View
  not yet tested; carry to the next onPC session (step 2 of the drill).

### Cue colors (headers background, songs foreground)

ProPresenter header rows carry a color, and presentation groups carry a
color; both are surfaced onto the sequence cues via MA3 **Appearance**
objects (Appearance pool 9001–9060, one per unique color, cached for the
session so rebuilds do not grow the show file).

- **Header marker cues** get the header color as a **background**:
  `Set Appearance N Property "BackR/BackG/BackB/BackAlpha"`, which the
  operator confirmed tints the cue's Num/Part/Name cells (separate from the
  small appearance "rectangle"). Applied and assigned via
  `Assign Appearance N At Sequence 9001 Cue P`.
- **No foreground property exists** (confirmed 2026-08-16 via the probe's
  `colors` action): `ForeR/G/B`, `R/G/B`, `MarkerR/G/B`, and `ColorR/G/B` all
  had no effect, while the `BackR/G/B` reference tinted the row. MA3
  Appearances carry only a background color.
- **Song slide cues** therefore also use the **background**, but with the
  group color dialed down to `Seq.SONG_ALPHA` (default 0.35) so the row text
  stays readable and song rows read differently from the solid, full-alpha
  header dividers. Group colors are threaded `Model.presentationDetails` →
  `Cues` (cue `fgColor`) → `Seq`. Header opacity is capped at
  `Seq.HEADER_ALPHA` (0.6) AND scaled down by color luminance toward
  `Seq.HEADER_LUMA_TARGET` (0.32): the Sequence Sheet renders cue names in a
  fixed medium-grey that cannot be recolored per cue (the peek window draws
  its own white text; the native sheet does not), so bright header colors
  (yellow) would otherwise be unreadable. Dark headers keep the 0.6 ceiling;
  a bright yellow drops to ~0.36. `Seq.SONG_ALPHA` (default 0.35) tints song
  rows and `= nil` disables it. One Appearance per unique rgb+alpha, cached
  for the session (pool 9001–9060).

### On-console bring-up findings (2026-08-14, real plugin + PPControl)

- **Plugins share one Lua VM**: `Lua "Printf(type(PPMA3_CONTROL))"` printed
  `function` while the engine ran — the `_G` handoff between the engine and
  the PPControl shim works as designed.
- **Macro installation syntax works**: `Store Macro N` / `Store Macro N.1` /
  `Set Macro N.1 Property "Command" '…'` produced callable control macros
  (macros 9001/9002 observed firing PPControl).
- **`/v1/presentation/active/next/trigger` worked live (204)**, but
  **`…/previous/trigger` returned 404 repeatedly** — ProPresenter 404s these
  endpoints when it cannot step from its current state (e.g. at slide 0, or
  after next-from-idle starts a presentation at slide 0). **Decision: slide
  transport is computed from the cue model + last highlight** and issued as
  an explicit uuid/index (or playlist item) trigger, crossing presentation
  edges like ProPresenter's own arrows; the native endpoints remain only as
  the fallback when the position is unknown. 404s on outbound calls now
  carry an explanatory feedback suffix.
