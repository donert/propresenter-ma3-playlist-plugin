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
- **Stop:** closing the window (X button) is detected via `IsValid` on the
  next tick and ends the loop.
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
