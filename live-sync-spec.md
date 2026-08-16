# ProPresenter → grandMA3 Live Sync — Requirements, Design, Test Plan & Action Plan

**Project:** enhancement to `propresenter-ma3-playlist-plugin`
**Target platform:** grandMA3 v2.3.2 (onPC macOS for development; Wing XT / Windows for production), Lua 5.4
**ProPresenter:** network API v1 (developed against 21.3), host/port already configurable in-plugin (`PPMA3HOST`, `PPMA3PORT`)
**Audience:** implementation by Claude Code, extending the existing repo (`src/`, `docs/`, `tests/`, `probe/`, `test-assets/`)

---

## 1. Overview & Goals

The existing plugin renders an overlay **peek window** showing the active ProPresenter playlist with live slide status. 
This enhancement adds a **ProPresenter-synced status-and-control surface that lives inside a grandMA3 View**, 
built on a native **flat Sequence** (one cue per slide). 
The surface auto-scrolls and highlights the live slide natively, 
exposes tap/transport control of ProPresenter, 
and can be switched to a monitor-only mode.

Primary goals:
1. A persistent, view-resident live view of the service that tracks ProPresenter automatically.
2. Optional control of ProPresenter (transport + jump) from the console.
3. A safety mode that disables all outbound control (monitor-only).
4. Retain the existing overlay window as a quick peek.

Design intent (so implementation does not second-guess it): the plugin is a **headless data driver**. 
It does not own the status surface's window; 
it writes data into grandMA3 objects that a normal stored **View** displays. 
The one exception is the retained peek window, which remains the existing on-demand overlay.

---

## 2. Existing System — Baseline to Preserve

The current plugin already provides, and this enhancement must not regress:
- Overlay window with playlist name, per-item presentation name, live-item marker, current slide number, and arrangement-aware total slide counts (repeated Verse/Chorus groups counted as they play).
- Non-blocking networking with cooperative yields; the console UI never blocks.
- Graceful offline handling: last playlist stays visible, status line shows `OFFLINE … retrying`, polling backs off to a 5 s retry and recovers automatically.
- Settings stored in user variables and saved with the show file (dev vs. production ProPresenter addresses).
- Packaging as an importable `.xml` + `.lua` plugin; Setup UI for host/port.

The **peek window is retained as-is** and becomes one of two surfaces (see FR-40).

---

## 3. Scope

**In scope:** flat phantom sequence builder; automatic + manual rebuild; native highlight driver; separate control structure (transport + optional per-slide jump); monitor/control mode toggle with status display; retained peek window; a stored View composing the surface; reserved-pool management; tests and probes.

**Out of scope:** collapsible presentations (explicitly dropped — see §4); live slide **image/thumbnail** rendering; controlling lighting from ProPresenter; any change to the lighting show itself.

---

## 4. Approach Decision (recorded rationale)

A native **Layout** and a **custom Lua-drawn UI** were both considered.

- **Custom Lua-drawn UI** was rejected for the primary surface because a plugin-drawn overlay is transient and is **not captured or restored by the View system** — it cannot "live in a view," which is a hard requirement.
- **Layout Viewer** satisfies "lives in a view" and offers rich tiles, but its scroll-follow and pinned-control behaviors are fixture-oriented and semi-fixed, and it has no native section/collapse.
- **Flat Sequence + Sequence Sheet** was chosen: it is view-resident, and it gives **native auto-scroll and native active-cue highlight** for free — exactly the follow/highlight behavior wanted. Collapse is unavailable at the slide-as-cue level, but collapse was dropped, so this is not a cost. Presentation grouping is handled by in-band **header marker cues** and hierarchical cue numbering.

Decision: **flat sequence, one cue per slide, no collapse**, with control in a **separate structure** rather than triggered from the sequence body. If per-slide tap-to-jump proves native (see PQ-01), it is layered on via the per-cue Command field; otherwise jump lives in the control structure.

---

## 5. Design Structure

### 5.1 Component overview

| Component | Type | Responsibility |
|---|---|---|
| Sync engine | Lua plugin (extends existing) | Poll ProPresenter status; build/rebuild the phantom sequence; drive the highlight; own all networking (in and out). Headless. |
| Phantom sequence | Reserved Sequence pool object | One empty cue per expanded slide + header marker cues. Holds no fixture values. |
| Parked executor | Reserved executor | Hosts the phantom sequence so its cues can be `Goto`-driven and the active-cue frame renders. Must not affect lighting output. |
| `PPControl` plugin | Lua plugin (may be same file, separate component) | Argument-dispatched actions: transport, jump, rebuild, control-mode toggle. |
| Control macros | Reserved Macro pool objects | One-line triggers (`Plugin "PPControl" "<action>"`) assigned to executors/buttons. |
| Status View | Reserved View pool object | Composes the Sequence Sheet (with Show Notes) + control buttons into a stored, recallable screen arrangement. |
| Peek window | Existing overlay | On-demand quick status (retained). |

### 5.2 Reserved grandMA3 objects

All reserved pool numbers MUST be configurable constants at the top of the plugin and documented in the README so they never collide with lighting data. 
Provisional defaults (confirm against the production show file before use):

- Sequence pool slot: `PPMA3_SEQ` (e.g., 9001)
- Executor: `PPMA3_EXEC` (e.g., a parked executor page/number reserved for this)
- Macro pool range: `PPMA3_MACRO_BASE` (e.g., 9001–9010)
- View pool slot: `PPMA3_VIEW` (e.g., 9001)
- Appearance(s): header/marker + optional highlight styling
- User variables: `PPMA3HOST`, `PPMA3PORT` (existing), `PPMA3CONTROL` (new: 0 = monitor-only, 1 = control enabled)

### 5.3 Data model & index mapping

The contract shared by the builder, 
the highlight driver, 
and the jump action is a **stable bidirectional map**:

```
ProPresenter (playlist item i, presentation UUID, arrangement-expanded slide index s)
        <-->  grandMA3 cue number  P.S
```

- `P` = 1-based playlist-item index (presentations only; header items handled separately).
- `S` = 1-based expanded slide index within that presentation (arrangement-aware; a slide that repeats appears at multiple `S`).
- Reuse the **existing arrangement-expansion logic** so `S` matches how slides actually play.
- The map must survive rebuilds (rebuild regenerates it) and must round-trip: given a ProPresenter status, find the cue to highlight; given a tapped cue, find the ProPresenter target to trigger.

### 5.4 Sequence build specification

For each playlist item, in order:
- **Presentation item:** emit a **header marker cue** at whole number `P` (empty, marker/appearance-colored, name = presentation name), then one **slide cue** per expanded slide at `P.S`.
- **Playlist header/divider item** (ProPresenter header rows): emit a header marker cue only (name = header text, distinct appearance).

Per slide cue:
- **Cue Number** = `P.S` (use sub-decimals sufficient for large presentations, e.g. `3.01`–`3.40`; pick a scheme that supports the largest expected slide count).
- **Cue Name** = slide **group label** (Verse 1, Chorus, Bridge, Tag) when present; else truncated first line of slide text; else `Slide {S}`.
- **Cue Note** = fuller slide text (one or two lines). Surfaced live via the Sequence Sheet **Show Notes** panel, which displays the active cue's note = a live "current slide text" readout.
- **Cue Command (CMD)** = jump action, **only if PQ-01 confirms tap-to-goto** (see §5.7): `Plugin "PPControl" "goto,{P.S}"`.
- **Cues hold NO fixture values** (output-safe).

Header cues must be skipped by prev/next-slide transport and are non-actionable on tap 
(no-op or "jump to first slide of this presentation").

### 5.5 Highlight driver

- The phantom sequence is assigned to the **parked executor**. On each ProPresenter status update, the engine resolves the current target to `P.S` and issues `Goto {PPMA3_EXEC} Cue {P.S}` (or equivalent object-API pointer set) so the Sequence Sheet renders its native **active-cue (green) frame** on the live slide, and the sheet auto-scrolls to keep it in view.
- **ProPresenter status is the single source of truth** for the highlight. A tap/transport action is only a request; the highlight moves when the resulting status echo arrives.
- Echo/debounce: coalesce rapid status changes; do not thrash the pointer when the operator taps ahead of the echo.
- Offline: freeze or grey the highlight per existing OFFLINE handling; do not clear the sequence.

### 5.6 Control structure — transport

- A single `PPControl` plugin parses its argument (comma-delimited) and dispatches actions. Networking (outbound) lives here and reuses the engine's non-blocking transport.
- Actions: `next_slide`, `prev_slide`, `next_pres`, `prev_pres`, `goto,{P.S}`, `rebuild`, `toggle_control`.
- Each action is fronted by a **one-line macro** (`Plugin "PPControl" "next_slide"`, etc.) assigned to **executor buttons** (natural on Wing XT: map slide prev/next to hardware Go-/Go+; two more buttons for presentation prev/next) and/or on-screen buttons docked in the Status View.
- `next_pres`/`prev_pres` jump to the adjacent playlist **presentation** item's first slide, skipping header items; define first/last boundary behavior (no-op vs. wrap — default no-op).

### 5.7 Control structure — per-slide jump (probe-gated)

- **If PQ-01 passes** (a single tap on a Sequence Sheet cue row issues a `Goto`): the per-cue **CMD** field (§5.4) fires `Plugin "PPControl" "goto,{P.S}"` on tap. Because cues are empty, the `Goto` is output-safe; it just runs the CMD and moves the pointer.
- **If PQ-01 fails:** the Sequence Sheet is **status-only**. Provide arbitrary jump either from a small clickable cuelist / macro-tile control (in the control structure) or defer arbitrary jumps to the ProPresenter operator. Transport (relative) still works regardless.

### 5.8 Monitor / control mode toggle

- State in user variable `PPMA3CONTROL` (0 = monitor-only, 1 = control enabled), saved with the show.
- `toggle_control` flips `PPMA3CONTROL` and updates a visible status indicator:
  - Update the toggle macro's **appearance/label** (e.g., green "CONTROL ON" / red "MONITOR ONLY").
  - Reflect the same state in the Status View (sheet title area or a dedicated status field) and in the peek window status line.
- When `PPMA3CONTROL = 0`, **all outbound actions are suppressed** at the `PPControl` dispatch layer — transport, jump, and cue CMD calls become no-ops that give feedback ("control disabled"). The highlight driver keeps running (monitor still tracks). This prevents the console from driving ProPresenter during programming/rehearsal.
- Default on show load: monitor-only (safe default). Confirm with operator preference.

### 5.9 Rebuild lifecycle

Rebuild regenerates the phantom sequence and the index map from the current playlist.

- **Automatic trigger:** the engine tracks a **playlist fingerprint** = playlist UUID + ordered list of presentation UUIDs (+ per-presentation slide counts to catch in-place edits that keep the UUID). When the fingerprint changes — the stated "presentation UUID changed" case and its generalizations — auto-rebuild.
- **Manual trigger:** `Plugin "PPControl" "rebuild"` via a macro, as a force/catch-all (e.g., edits the fingerprint can't see).
- **Safe rebuild:** rebuilding must not leave the highlight dangling. Rebuild into the reserved slot, re-resolve the current slide, and re-issue the highlight `Goto`. Avoid unnecessary churn (diff where practical) to limit show-file growth; a full rebuild is acceptable if the pointer is restored cleanly afterward.
- Rebuild must be non-blocking (cooperative yields), like the poll loop.

### 5.10 Peek window (retained)

- Existing overlay remains, launched on demand (pool item / macro / executor), unchanged in behavior, as a quick status glance independent of the Status View.
- It should read the same engine state (current playlist, live item/slide, connection status, and now control-mode state) so the two surfaces never disagree.

### 5.11 Networking

- One networking module owns **both** the inbound status poll and the outbound commands; both non-blocking with cooperative yields. Outbound must never block the UI even if ProPresenter is slow/unreachable.
- Reuse existing backoff/offline semantics for outbound failures (queue-and-drop or no-op with feedback; do not stall).
- macOS caveat retained: never target `127.0.0.1:1025` (Apple FinderSync); use the LAN IP.

### 5.12 View / screen composition

- Build the **Status View** once (Sequence Sheet with Show Notes enabled + control buttons), store it to `PPMA3_VIEW`, assign to a View button/executor. The sequence *data* lives in the show file independently; the View only decides whether the sheet is on screen.
- Target surface: the fixed booth touchscreen (Dell P2424HT) and/or the Wing XT command surface — confirm which carries the control buttons vs. hardware executors.

---

## 6. Functional Requirements

Build / data:
- **FR-01** Build a flat phantom sequence with one cue per arrangement-expanded slide, in playlist order.
- **FR-02** Emit a header marker cue per presentation (name = presentation name) and per ProPresenter playlist header item (name = header text), visually distinct.
- **FR-03** Number cues `P.S`; whole numbers = presentation headers; sub-decimals = slides; scheme supports the largest expected slide count.
- **FR-04** Cue Name = group label → truncated first line → `Slide {S}` fallback.
- **FR-05** Cue Note = fuller slide text; enable Show Notes so the active cue's note displays live.
- **FR-06** Cues store no fixture values (output-safe).
- **FR-07** Maintain a stable bidirectional map (ProPresenter target ↔ cue `P.S`), arrangement-aware, regenerated on rebuild.

Highlight:
- **FR-10** Drive the native active-cue frame to the live slide via `Goto` on the parked executor, on every status change.
- **FR-11** Sequence Sheet auto-scrolls to keep the live cue visible (native).
- **FR-12** ProPresenter status is authoritative for the highlight; taps are requests only.
- **FR-13** Offline: retain last state, freeze/grey highlight, recover automatically.

Control:
- **FR-20** Provide transport actions: next/prev slide, next/prev presentation — as macros calling `PPControl`.
- **FR-21** next/prev presentation targets adjacent presentation's first slide, skips header items, defined boundary behavior.
- **FR-22** (PQ-01 pass) Tapping a slide cue jumps ProPresenter to that slide via the cue CMD.
- **FR-23** (PQ-01 fail) Provide arbitrary jump via the control structure or document it as ProPresenter-operator-only; relative transport still functions.
- **FR-24** Header cues are non-actionable / skipped by slide transport.

Mode:
- **FR-30** `PPMA3CONTROL` user variable persists control mode with the show; default monitor-only.
- **FR-31** A toggle macro flips the mode and updates a visible status indicator (macro appearance + Status View + peek window).
- **FR-32** In monitor-only mode, all outbound control is suppressed with feedback; the monitor/highlight continues.

Rebuild:
- **FR-35** Auto-rebuild when the playlist fingerprint (playlist UUID + presentation UUIDs + slide counts) changes.
- **FR-36** Manual rebuild via macro (`rebuild`).
- **FR-37** Rebuild restores the highlight to the current slide and is non-blocking.

Surfaces / packaging:
- **FR-40** Retain the existing peek window, launchable on demand, sharing engine state (incl. control mode).
- **FR-41** Provide a stored Status View composing the Sequence Sheet (Show Notes on) + control buttons.
- **FR-42** Reserved pool numbers are configurable constants and documented.
- **FR-43** Ship as importable `.xml` + `.lua`, consistent with existing packaging and Setup UI.

---

## 7. Non-Functional Requirements

- **NFR-01** All operations non-blocking (cooperative yields); UI never stalls, online or offline.
- **NFR-02** Highlight latency from ProPresenter change to frame move within an acceptable bound (define target, e.g. ≤ ~500 ms with the chosen poll/stream cadence); evaluate status streaming vs. polling.
- **NFR-03** Show-file growth from rebuilds is bounded; no unbounded pool churn.
- **NFR-04** No effect on lighting output under any state (build, rebuild, highlight, offline).
- **NFR-05** Reserved objects never collide with lighting show data; documented and configurable.
- **NFR-06** Behavior verified on Wing XT / Windows and onPC macOS; worst-case service size (many presentations × many slides) tested on real hardware.
- **NFR-07** Safe defaults: monitor-only on load; taps cannot accidentally drive ProPresenter when disabled.

---

## 8. Open Questions / Probes (validate FIRST, using `probe/`)

These gate design choices; resolve before committing the affected code.

- **PQ-01 (blocking for jump design):** Does a single tap on a Sequence Sheet cue row issue a `Goto` (firing the cue's CMD), or only select? Determines FR-22 vs FR-23.
- **PQ-02:** Does a plugin-**driven** `Goto` (not a live Go) render the native active-cue green frame and trigger auto-scroll on a parked executor? Confirms the highlight mechanism.
- **PQ-03:** Confirm `Goto` on empty (valueless) cues produces no lighting output and cannot grab attributes.
- **PQ-04:** Can the plugin update a **macro's appearance/label** at runtime (for the control-mode indicator)? If not, choose an alternate indicator.
- **PQ-05:** Confirm argument passing `Plugin "PPControl" "goto,3.01"` reaches `main(display, argument)` intact and dispatch parsing works.
- **PQ-06:** Confirm the Sequence Sheet (with Show Notes) persists and recalls correctly inside a stored View, including sheet settings.
- **PQ-07:** ProPresenter API — confirm the exact endpoints/fields for: active playlist + presentation UUIDs, current slide index (arrangement-expanded), and the trigger-by-index/uuid call used for `goto`/transport; confirm a status-stream option for NFR-02.
- **PQ-08:** Parked-executor strategy — confirm an executor can host the sequence for highlighting without appearing in normal playback in a way an operator's "Off/Release" would clear; protect if needed.

---

## 9. Test Plan

Mirror the existing test levels (desktop unit, mock-integration, live, on-console manual). New cases:

**Unit (desktop Lua, no network)**
- **TC-U01** Playlist → cue model: correct `P.S` numbering, header cues, ordering.
- **TC-U02** Arrangement expansion: repeated groups produce the correct number/position of slide cues; map round-trips.
- **TC-U03** Cue Name fallback chain (group label → first line → `Slide n`).
- **TC-U04** Fingerprint computation: changes iff playlist UUID / presentation UUIDs / slide counts change.
- **TC-U05** Control-mode gate: with `PPMA3CONTROL=0`, dispatch suppresses all outbound actions and returns feedback; with `=1`, actions dispatch.
- **TC-U06** Transport target math: next/prev slide and presentation, header-skipping, boundary behavior.

**Integration (mock ProPresenter)**
- **TC-I01** Status change → correct highlight `Goto` emitted for the mapped cue.
- **TC-I02** Presentation UUID change → auto-rebuild fires once; highlight restored.
- **TC-I03** In-place slide-count change → auto-rebuild (via slide-count fingerprint) or manual rebuild restores correctness.
- **TC-I04** Jump request (control enabled) emits correct ProPresenter trigger; suppressed when disabled.
- **TC-I05** Offline mid-service: last state retained, highlight frozen/greyed, recovery on reconnect.
- **TC-I06** Echo/debounce: rapid status changes don't thrash; tapping ahead converges to ProPresenter truth.

**On-console manual (Wing XT + booth touchscreen)** — gated by probes
- **TC-M01** Status View recalls with Sequence Sheet + Show Notes + controls intact.
- **TC-M02** Live service: highlight tracks and auto-scrolls; Show Notes shows current slide text.
- **TC-M03** Transport buttons (hardware + on-screen) drive ProPresenter correctly.
- **TC-M04** Tap-to-jump (if PQ-01 passed) triggers the right slide; output-safe.
- **TC-M05** Mode toggle updates macro appearance + Status View + peek window; disabled mode blocks all control.
- **TC-M06** Manual rebuild macro; auto-rebuild on new service load; highlight restored each time.
- **TC-M07** Peek window coexists and agrees with the Status View.
- **TC-M08** No lighting output/attribute grab in any state; worst-case service size performs acceptably.

---

## 10. Action Plan (phased)

**Phase 0 — Probes.** Implement/extend `probe/` to resolve PQ-01…PQ-08. Record outcomes in `docs/design.md`. Do not build jump (FR-22/23) or the highlight path until PQ-01/PQ-02/PQ-03 are answered.

**Phase 1 — Sequence builder.** Playlist → phantom sequence (FR-01…FR-07) into the reserved slot; reuse arrangement expansion; unit tests TC-U01…TC-U03. No control yet.

**Phase 2 — Highlight driver.** Parked executor + status-driven `Goto` (FR-10…FR-13); echo/debounce; offline; TC-I01, TC-I05, TC-I06.

**Phase 3 — Control structure.** `PPControl` dispatch + transport macros + executors (FR-20/21/24); jump via CMD or fallback per PQ-01 (FR-22/23); TC-U06, TC-I04.

**Phase 4 — Monitor/control mode.** `PPMA3CONTROL` + toggle macro + status indicators + suppression (FR-30…FR-32); TC-U05, TC-M05.

**Phase 5 — Rebuild lifecycle.** Fingerprint auto-trigger + manual macro + safe rebuild/highlight restore (FR-35…FR-37); TC-U04, TC-I02, TC-I03.

**Phase 6 — Surfaces & packaging.** Retain/integrate peek window (FR-40); build & store Status View (FR-41); reserved-object constants + README (FR-42); `.xml`+`.lua` packaging & Setup (FR-43).

**Phase 7 — Hardening.** Full on-console manual pass on Wing XT + booth touchscreen (TC-M01…TC-M08); latency tuning (NFR-02); worst-case sizing (NFR-06); docs finalization.

---

## 11. Appendix — grandMA3 Mechanics Reference (verified against MA docs)

For implementation reference; verify exact syntax/behavior in the probe on v2.3.2.

- **Cue text fields:** cues have a **Name** and an editable **Note**; the Sequence Sheet's **Show Notes** panel can display the note of the currently active/selected cue (live "current slide text" surface).
- **Active-cue indication:** the Sequence Sheet marks the active cue with a green frame; the sheet is view-resident (Add Window → Common → Sequence Sheet).
- **Per-cue Command (CMD):** each cue has a Command field executed when the cue is triggered; settable via `Set Cue x Property "Command" "…"`.
- **Per-cue appearance / marker color:** appearances/marker colors are assignable per cue (header styling / highlight accent).
- **Cue numbering:** hierarchical/decimal cue numbers are supported (e.g., 3.01).
- **Plugin arguments:** `Plugin ["Name"|Num](.Component)("Argument")`; the plugin's main function receives the argument string. Community convention: comma-delimited `action,value`, parsed in `main`.
- **Views:** a View is a stored screenshot of the windows in the user-definable area; only real data-backed windows persist in a view (a plugin-drawn overlay does not) — the reason the primary surface is a Sequence Sheet, not a custom overlay.
- **ProPresenter API:** v1, port 1025; already reached by the existing non-blocking client. Confirm exact status/trigger endpoints in PQ-07. macOS: never use `127.0.0.1` (FinderSync); use LAN IP.

### Repository integration notes for Claude Code
- Extend the existing structure: engine + `PPControl` under `src/`; probes under `probe/`; tests under `tests/` (unit desktop Lua + mock server) and `test-assets/` fixtures; documentation updates to `docs/design.md` and `docs/test-strategy.md`; update `README.md` and `requirements.md`.
- Match existing conventions: non-blocking cooperative-yield networking; settings in user variables saved with the show; importable `.xml` + `.lua` packaging; Setup UI patterns.
- Keep all reserved pool numbers as named constants in one place and document them.
