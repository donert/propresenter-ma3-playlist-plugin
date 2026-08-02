#!/usr/bin/env python3
"""Mock ProPresenter API server for plugin integration tests.

Serves the captured ProPresenter 21.3 fixtures from test-assets/fixtures/,
so the plugin's full polling path (active playlist -> items -> slide counts
-> slide index) can be tested without a real ProPresenter.

Usage:  python3 tests/mock_propresenter.py [port] [scenario]

Scenarios:
  normal      - serve all fixtures (default)
  noplaylist  - /v1/playlist/active reports nulls (nothing triggered from a playlist)
  focusedonly - playlist/active reports nulls but playlist/focused works
                (reproduces ProPresenter 21.3 behavior when the live
                presentation was not triggered via the playlist-active path)
  error500    - every /v1/* request returns HTTP 500
"""

import http.server
import pathlib
import sys

FIXTURES = pathlib.Path(__file__).resolve().parent.parent / "test-assets" / "fixtures"

ROUTES = {
    "/version": "version.json",
    "/v1/playlist/active": "playlist_active.json",
    "/v1/playlist/focused": "playlist_focused.json",
    "/v1/playlist/BF22F078-B00F-4EB4-80B8-5A5B36E7F7D0": "playlist_items.json",
    "/v1/presentation/slide_index": "presentation_slide_index.json",
    "/v1/presentation/AE39E643-F347-4447-B592-8AEF9E027545": "presentation_3slides.json",
    "/v1/presentation/9DF89FF3-5198-4FF5-A10B-4ACB96C7D567": "presentation_1slide.json",
    "/v1/presentation/FB8C4B89-3E84-43B6-BD09-B25636A36ABE": "presentation_longname.json",
}

NO_PLAYLIST = (b'{"presentation": {"playlist": null, "item": null, "playlist_item": null},'
               b' "announcements": {"playlist": null, "item": null, "playlist_item": null}}')

PORT = int(sys.argv[1]) if len(sys.argv) > 1 else 10250
SCENARIO = sys.argv[2] if len(sys.argv) > 2 else "normal"


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def do_GET(self):
        path = self.path.split("?")[0]
        if SCENARIO == "error500" and path.startswith("/v1/"):
            self.send_error(500, "injected failure")
            return
        if SCENARIO in ("noplaylist", "focusedonly") and path == "/v1/playlist/active":
            self.respond(NO_PLAYLIST)
            return
        if SCENARIO == "noplaylist" and path == "/v1/playlist/focused":
            self.send_error(404, "no focused playlist")
            return
        fixture = ROUTES.get(path)
        if fixture is None:
            self.send_error(404, "no fixture for " + path)
            return
        self.respond((FIXTURES / fixture).read_bytes())

    def respond(self, body: bytes):
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, fmt, *args):
        pass  # keep test output clean


if __name__ == "__main__":
    server = http.server.ThreadingHTTPServer(("127.0.0.1", PORT), Handler)
    print(f"mock ProPresenter on 127.0.0.1:{PORT} scenario={SCENARIO}", flush=True)
    server.serve_forever()
