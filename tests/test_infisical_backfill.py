"""Loopback transport tests for scripts/lib/infisical-backfill.py.

The backfill's Infisical calls go through a curl subprocess helper, not
urllib:  Infisical's edge refuses Python-urllib clients with HTTP 403
(error code 1010).  These tests pin the transport contract the callers
rely on — a 200 JSON round-trip, a non-2xx status surfacing as an
HTTPError carrying its code, a redirect refused rather than followed,
and an oversize response refused — against a loopback server only.
"""

import http.server
import importlib.util
import json
import threading
import unittest
import urllib.error
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts" / "lib" / "infisical-backfill.py"

spec = importlib.util.spec_from_file_location("infisical_backfill", SCRIPT)
backfill = importlib.util.module_from_spec(spec)
spec.loader.exec_module(backfill)


class _Handler(http.server.BaseHTTPRequestHandler):
    routes = {}
    hits = []
    seen_headers = []

    def do_GET(self):
        type(self).hits.append(self.path)
        type(self).seen_headers.append(dict(self.headers.items()))
        status, body, extra = type(self).routes.get(
            self.path, (404, b'{"error": "not found"}', {})
        )
        self.send_response(status)
        for key, value in extra.items():
            self.send_header(key, value)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *_args):
        pass


class InfisicalTransportTests(unittest.TestCase):
    def serve(self, routes):
        _Handler.routes = routes
        _Handler.hits = []
        _Handler.seen_headers = []
        server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), _Handler)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        self.addCleanup(server.shutdown)
        self.addCleanup(server.server_close)
        return f"http://127.0.0.1:{server.server_address[1]}"

    def test_200_json_round_trip(self):
        base = self.serve({"/ok": (200, b'{"a": 1}', {})})
        body = backfill._infisical_get(base + "/ok", "st.test-token")
        self.assertEqual(json.loads(body), {"a": 1})
        seen = _Handler.seen_headers[-1]
        self.assertEqual(seen.get("Authorization"), "Bearer st.test-token")
        self.assertEqual(seen.get("User-Agent"), "Clutch/infisical-backfill/1.0")

    def test_verify_service_token_round_trip(self):
        metadata = {
            "projectId": "proj-1",
            "expiresAt": "2999-01-01T00:00:00.000Z",
            "permissions": ["read"],
            "scopes": [{"secretPath": "/", "environment": "prod"}],
        }
        base = self.serve(
            {"/api/v2/service-token": (200, json.dumps(metadata).encode(), {})}
        )
        self.assertTrue(
            backfill.verify_service_token(base, "st.test-token", "proj-1", "prod", "/", "read")
        )

    def test_non_2xx_surfaces_as_http_error_with_code(self):
        base = self.serve({"/no": (403, b'{"error": "no"}', {})})
        with self.assertRaises(urllib.error.HTTPError) as caught:
            backfill._infisical_get(base + "/no", "st.test-token")
        self.assertEqual(caught.exception.code, 403)

    def test_verify_service_token_is_false_on_http_error(self):
        base = self.serve({"/api/v2/service-token": (403, b'{"error": "no"}', {})})
        self.assertFalse(
            backfill.verify_service_token(base, "st.test-token", "proj-1", "prod", "/", "read")
        )

    def test_redirect_is_raised_not_followed(self):
        base = self.serve(
            {
                "/redir": (302, b"", {"Location": "/ok"}),
                "/ok": (200, b'{"a": 1}', {}),
            }
        )
        with self.assertRaises(urllib.error.HTTPError) as caught:
            backfill._infisical_get(base + "/redir", "st.test-token")
        self.assertEqual(caught.exception.code, 302)
        self.assertNotIn("/ok", _Handler.hits)

    def test_oversize_response_is_refused(self):
        base = self.serve({"/big": (200, b"x" * 4096, {})})
        ceiling = backfill._TRANSPORT_CEILING
        backfill._TRANSPORT_CEILING = 64
        self.addCleanup(setattr, backfill, "_TRANSPORT_CEILING", ceiling)
        with self.assertRaisesRegex(urllib.error.URLError, "size limit") as caught:
            backfill._infisical_get(base + "/big", "st.test-token")
        self.assertNotIsInstance(caught.exception, urllib.error.HTTPError)


if __name__ == "__main__":
    unittest.main()
