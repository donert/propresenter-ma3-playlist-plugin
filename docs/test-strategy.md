# Test Strategy — ProPresenter Playlist Plugin for grandMA3

## Test levels and automation approach

| Level | What runs | Automated? | How |
|-------|-----------|------------|-----|
| 1. Unit | `Json`, `Http.parseResponse`, `Model` (pure logic) | **Yes** | `lua tests/unit_tests.lua` — desktop Lua 5.4 (same version as MA3), asserts against captured ProPresenter 21.3 fixtures |
| 2. Mock integration | Full polling engine (`App.tick`, real sockets, real HTTP) with the MA3 UI layer stubbed | **Yes** | `bash tests/run_integration_mock.sh` — Python mock ProPresenter serves the fixtures; output content is asserted |
| 3. Live integration | Same engine against a real ProPresenter | Semi (run on demand) | `lua tests/integration_live.lua <host> [port] [ticks]` |
| 4. On-console manual | The real plugin in grandMA3 onPC / console | No — MA3 offers no plugin test harness | Checklist below, using the canonical test playlist |
| 5. Platform verification | Level-4 subset on the production platform (onPC Wing XT, Windows) | No | Checklist below |

**Why this split:** grandMA3 provides no way to script or headlessly drive a
plugin, so anything touching MA3 APIs (UI, UserVars, coroutine scheduling) can
only be verified manually on-console. The design deliberately concentrates
all parsing and polling logic in pure/portable modules so the large majority
of the behavior is covered by levels 1–3, which run on any machine with
`lua5.4` + LuaSocket (`luarocks install luasocket`) and `python3` — and are
CI-ready as-is.

**Canonical test data:** the ProPresenter playlist **"MA3 Plugin Test
Playlist"** (export stored in `test-assets/`), containing: a 0-slide
placeholder, three header rows, a 3-slide presentation, a 1-slide
presentation, and a presentation with a very long name. The JSON fixtures in
`test-assets/fixtures/` were captured from ProPresenter 21.3 with this
playlist active, so all levels test against the same known dataset.

## Level 1 — Unit tests (automated, 34 cases)

Run: `lua tests/unit_tests.lua` (repo root). Groups:

- **JSON decoder** (10): objects/arrays/numbers/booleans, string escapes,
  unicode escapes, null sentinel, empty containers, malformed input rejected,
  trailing garbage rejected, whitespace tolerance.
- **HTTP response parsing** (5): Content-Length body, chunked
  transfer-encoding body, close-delimited body, malformed response rejected,
  non-200 status surfaced.
- **Model vs fixtures** (19): active playlist/item UUID extraction, null
  ("nothing active") handling, row building (count, item types incl.
  placeholder→other, header), presentation-target UUID mapping, long-name
  preservation, slide-count summation (3 and 1), slide-index parsing
  (0-based, UUID, name), fingerprint stability/change detection, empty
  playlist.

## Level 2 — Mock integration (automated)

Run: `bash tests/run_integration_mock.sh`. Boots
`tests/mock_propresenter.py` (fixtures on `127.0.0.1:10250`), drives 5 real
poll ticks through `App.tick` with real TCP, then asserts the rendered
output: correct title, `>` marker on the active row, "slide 1 of 3" on the
active row, header row present, placeholder row present, long name present.
Also verifies the error path: a request to a dead port must fail cleanly in
well under the request deadline (no hang, no raise).

Mock scenarios available for manual exploration:
`python3 tests/mock_propresenter.py 10250 [normal|noplaylist|error500]`.

## Level 3 — Live integration (on demand)

Run with ProPresenter up: `lua tests/integration_live.lua <host> 1025 5`.
Same engine and assertions philosophy as level 2 but against real
ProPresenter — catches API drift between ProPresenter versions. Note the
macOS FinderSync trap: use the machine's LAN IP, never `127.0.0.1`, when
ProPresenter runs on a Mac (see design.md).

## Level 4 — On-console manual test cases

Prerequisites: plugin imported (see README), ProPresenter running the
canonical test playlist, correct IP/port configured via Setup.

| ID | Case | Steps | Expected |
|----|------|-------|----------|
| M1 | Install & launch | Import plugin, click pool item | Window appears; status "Connected to ip:port"; no console errors |
| M2 | Table contents | Trigger an item in the test playlist in ProPresenter, compare window to playlist | All 7 items listed in order; headers centered; names correct incl. full/truncated long name |
| M3 | Active indicator | Trigger "MA3 Plugin Test - 3 slides" | `>` in column 1 of that row within ~1 s; title bar shows the playlist name |
| M4 | Slide index | Advance slides 1→2→3 in ProPresenter | Column 3 shows 1, 2, 3 (1-based) on the active row only |
| M5 | Slide totals | Wait ~3 s after playlist load | Column 4 shows 3 and 1 on presentation rows; blank for headers and the placeholder |
| M5b | Arrangement totals | Switch to a playlist whose song uses an arrangement with repeated groups; note its real slide count in ProPresenter | Column 4 shows the arrangement-expanded total; advancing to the last slide shows N of N |
| M6 | Active item change | Trigger the 1-slide presentation | `>` moves; column 3 clears on the old row, shows 1 on the new |
| M7 | Playlist switch | Trigger an item from a different playlist | Table rebuilds to the new playlist within ~1 s |
| M8 | Library trigger | Present a library presentation not in any playlist | Playlist stays displayed; no false slide index on any row; title shows live presentation |
| M9 | No playlist ever | Restart plugin with nothing triggered from a playlist | Empty table, title shows live presentation (if any), status "no active playlist"; no errors |
| M10 | ProPresenter quit | Quit ProPresenter while window open | Status flips to OFFLINE with reason; last table stays; console UI stays fully responsive |
| M11 | Recovery | Relaunch ProPresenter | Within ~5 s status returns to Connected; data resumes updating |
| M12 | Network loss | Pull network cable / disable interface (Wing XT) | Same as M10/M11; no console freeze at any point |
| M13 | Settings change | Setup → enter new IP/port | Values prompt pre-filled; polling retargets; bad port (text/out-of-range) rejected, keeps old |
| M14 | Settings persistence | Change settings, save show, restart session, load show, run plugin | Plugin uses the saved IP/port (UserVars restored from show file) |
| M15 | Re-run supersede | Click the plugin pool item while already running | Old window replaced by one new window; only one polling loop (check Command Line History) |
| M16 | Window close | Close via X | Window gone; "PPMA3: window closed, stopping" logged; no further polling |
| M17 | UI responsiveness | While connected AND while offline, operate the console (views, encoders, playback) | No stutter or freeze attributable to the plugin |
| M18 | Long session | Leave running ≥ 1 hour during rehearsal | No degradation, no memory-related errors, still updating |
| M19 | Column titles | Open the window | Title row reads Presentation / Slide / Total / Groups, blank over the marker column |
| M20 | Number alignment | View a row with slide values | Slide and Total values centered in their columns |
| M21 | Header colors | Load the test playlist (colored headers) | Header rows tinted red / yellow / purple at reduced opacity, text readable, no "could not resolve" log lines |
| M22 | Groups column | Trigger a song with an arrangement, advance slides | Active row shows "current > next" group; "(end)" on the last slide; blank for presentations with unnamed groups |
| M23 | Row highlight | Move activation between presentations | Active row highlighted light grey in addition to ">"; previously active row returns to the normal background (not black); header tints unaffected |

## Level 5 — Production platform verification (onPC Wing XT)

Before first production use, repeat on the Wing XT (Windows): **M1, M3, M4,
M10, M11, M12, M13, M14, M17**, plus a quick visual pass of **M19–M23**. Rationale: same MA3 software but different
OS network stack and different ProPresenter instance — connect behavior,
error strings, and timing are the credible differences; pure logic is already
covered.

## Live-sync enhancement coverage (in development)

The live-sync feature (live-sync-spec.md) extends the same levels:

**Level 1 additions** (`lua tests/unit_tests.lua`, now 144 cases): `Cues`
(TC-U01..U04: numbering, headers, name fallback, arrangement round-trip,
fingerprint), `Dispatch` (TC-U05/U06: control gate, transport math, header
skipping, boundaries), `Seq` (command-stream materializer, quote
sanitizing, no-CMD invariant), `Http` streaming (chunked parser split at
every byte boundary, stream state machine on a scripted socket), and App
live-sync (TC-I01/I02/I03/I06 at unit level: rebuild triggers, highlight
debounce, stale-item guard, control actions with HTTP stubbed).

**Level 2 additions**: the integration harness captures the engine's
console-command stream and the mock run asserts the phantom sequence is
materialized (`Store Sequence 9001 Cue 3.01`) and the live slide
highlighted (`Goto Sequence 9001 Cue 3.01`) in both scenarios.

**Level 4 additions** (on-console, per live-sync-spec.md §9 TC-M01..M08):
import both plugins, run the peek plugin, then verify — sequence 9001
builds and tracks; Sequence Sheet + Show Notes in a stored View recalls
(PQ-06); transport macros drive ProPresenter; mode toggle gates control and
restyles macro 9006; manual + auto rebuild restore the highlight; no
lighting output in any state.

## Regression policy

Any code change: levels 1–2 must pass (they are fast; run both). Changes
touching `Http` or `App`: also run level 3 against a real ProPresenter.
Changes touching `Ui` or the main loop: also re-run M1, M3, M15, M16.
ProPresenter upgrades on the production machine: re-run level 3 against it,
then M2–M5.
