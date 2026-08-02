# ProPresenter to grandMA3 Playlist Plugin

A grandMA3 (v2.3.2) Lua plugin that displays the active ProPresenter playlist
in an on-console window: each presentation in the playlist, which one is live,
the current slide number, and the total slide count — kept updated as the
ProPresenter operator moves through the service.

> **Status: in development.** Phase 1 (platform validation). The full README
> with installation instructions lands with the first working release.

## Repository layout

| Path | Contents |
|------|----------|
| `requirements.md` | Original project requirements |
| `probe/` | Sandbox probe plugin — validates MA3 platform assumptions (run first) |
| `test-assets/fixtures/` | Captured JSON responses from a live ProPresenter 21.3 API, using the test playlist |
| `test-assets/` | Exported ProPresenter test playlist ("Test Playlist for MA3 Plugin") |
| `src/` | Plugin source (Phase 2) |
| `docs/` | design.md and test-strategy.md (Phase 4) |
