#!/usr/bin/env python3
"""Hermetic unit tests for ext/photoprism-ha-auth.py."""

from __future__ import annotations

import importlib.util
import json
import sys
import tempfile
import threading
import unittest
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
SCRIPT_PATH = REPO_ROOT / "ext" / "photoprism-ha-auth.py"

spec = importlib.util.spec_from_file_location("photoprism_ha_auth", SCRIPT_PATH)
assert spec and spec.loader
mod = importlib.util.module_from_spec(spec)
sys.modules["photoprism_ha_auth"] = mod
spec.loader.exec_module(mod)


class FakeClock:
    def __init__(self, start: float = 1_700_000_000.0) -> None:
        self.now = start

    def __call__(self) -> float:
        return self.now

    def advance(self, seconds: float) -> None:
        self.now += seconds


class HelpersTest(unittest.TestCase):
    def test_sanitize_next(self) -> None:
        self.assertEqual(mod.sanitize_next(None), "/")
        self.assertEqual(mod.sanitize_next("/library/browse?q=cat"), "/library/browse?q=cat")
        self.assertEqual(mod.sanitize_next("https://evil.example"), "/")
        self.assertEqual(mod.sanitize_next("//evil.example"), "/")
        self.assertEqual(mod.sanitize_next("/\\evil"), "/")
        self.assertEqual(mod.sanitize_next("/_pp_auth/login"), "/")
        self.assertEqual(mod.sanitize_next("/foo\r\nbar"), "/")

    def test_display_user_name(self) -> None:
        self.assertEqual(mod.display_user_name("nathan"), "Nathan")
        self.assertEqual(mod.display_user_name("nathan@nathan.gs"), "Nathan")
        self.assertEqual(mod.display_user_name("femke"), "Femke")

    def test_describe_user_agent(self) -> None:
        self.assertEqual(
            mod.describe_user_agent("Mozilla/5.0 (Windows NT 10.0; Win64; x64) Chrome/130.0 Edg/130.0"),
            "Edge on Windows",
        )
        self.assertEqual(
            mod.describe_user_agent("Mozilla/5.0 (Macintosh; Intel Mac OS X 14_0) Firefox/130.0"),
            "Firefox on macOS",
        )
        self.assertEqual(mod.describe_user_agent(""), "unknown browser")

    def test_format_duration(self) -> None:
        self.assertEqual(mod.format_duration(3600), "1 hour")
        self.assertEqual(mod.format_duration(86400), "24 hours")
        self.assertEqual(mod.format_duration(60), "1 minute")
        self.assertEqual(mod.format_duration(300), "5 minutes")
        self.assertEqual(mod.format_duration(45), "45 seconds")

    def test_parse_cookies_ignores_malformed(self) -> None:
        cookies = mod.parse_cookies("badchunk; pp_ha_auth=abc.123; weird=[x:y]")
        self.assertEqual(cookies["pp_ha_auth"], "abc.123")
        self.assertEqual(cookies["weird"], "[x:y]")

    def test_session_key_creation_permissions(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            key_path = Path(td) / "sub" / "session.key"
            k1 = mod.load_or_create_session_key(str(key_path))
            k2 = mod.load_or_create_session_key(str(key_path))
            self.assertEqual(k1, k2)
            self.assertGreaterEqual(len(k1), 32)
            self.assertEqual(key_path.stat().st_mode & 0o777, 0o600)


class AuthStateTest(unittest.TestCase):
    def setUp(self) -> None:
        self.clock = FakeClock()
        self.sent: list[mod.Challenge] = []
        self.cfg = mod.Config(session_ttl_seconds=3600, challenge_ttl_seconds=120)
        self.state = mod.AuthState(
            self.cfg,
            session_key=b"a" * 64,
            notifier=self.sent.append,
            clock=self.clock,
        )

    def test_session_token_bound_to_user_tamper_expiry(self) -> None:
        tok = self.state.make_session_token("nathan@nathan.gs")
        self.assertTrue(self.state.verify_session_token(tok, "nathan@nathan.gs"))
        self.assertFalse(self.state.verify_session_token(tok, "femke"))
        self.assertFalse(self.state.verify_session_token(tok, ""))
        tampered = tok[:-1] + ("0" if tok[-1] != "0" else "1")
        self.assertFalse(self.state.verify_session_token(tampered, "nathan@nathan.gs"))
        self.clock.advance(3601)
        self.assertFalse(self.state.verify_session_token(tok, "nathan@nathan.gs"))

    def test_user_target_routing_and_unknown_user_rejected(self) -> None:
        c_n, s_n, _ = self.state.start_challenge("nathan", "/", "203.0.113.5", "Chrome Windows")
        self.assertEqual(s_n, 200)
        assert c_n is not None
        self.assertEqual(c_n.notify_service, "mobile_app_nphone_p10pro")

        # Femke is NOT blocked by Nathan's per-user cooldown.
        c_f, s_f, _ = self.state.start_challenge("femke", "/", "203.0.113.6", "Firefox Windows")
        self.assertEqual(s_f, 200)
        assert c_f is not None
        self.assertEqual(c_f.notify_service, "mobile_app_fphone")

        # Unknown user fails closed.
        c_u, s_u, _ = self.state.start_challenge("wesley", "/", "203.0.113.7", "Chrome Linux")
        self.assertIsNone(c_u)
        self.assertEqual(s_u, 403)

    def test_approve_flow_single_use_and_user_isolation(self) -> None:
        c, status, err = self.state.start_challenge("femke", "/albums", "203.0.113.5", "Chrome/130 Windows")
        self.assertEqual(status, 200, err)
        assert c is not None
        self.assertEqual(len(self.sent), 1)
        self.assertEqual(self.state.poll_challenge(c.challenge_id, "nathan")[0], "expired")
        self.assertEqual(self.state.poll_challenge(c.challenge_id, "femke")[0], "pending")
        self.assertEqual(
            self.state.handle_ha_action(f"pp_approve_{c.callback_token}"),
            "approved",
        )
        # Replaying callback fails because challenge is no longer pending.
        self.assertIsNone(self.state.handle_ha_action(f"pp_approve_{c.callback_token}"))
        # Another user still cannot consume Femke's approved challenge.
        self.assertEqual(self.state.poll_challenge(c.challenge_id, "nathan")[0], "expired")
        poll_status, polled = self.state.poll_challenge(c.challenge_id, "femke")
        self.assertEqual(poll_status, "approved")
        assert polled is not None
        self.assertEqual(polled.next_url, "/albums")
        # Consumed on first poll.
        self.assertEqual(self.state.poll_challenge(c.challenge_id, "femke")[0], "expired")

    def test_deny_and_expiry(self) -> None:
        c, status, _ = self.state.start_challenge("nathan", "/", "203.0.113.5", "Firefox Linux")
        self.assertEqual(status, 200)
        assert c is not None
        self.assertEqual(self.state.handle_ha_action(f"pp_deny_{c.callback_token}"), "denied")
        self.assertEqual(self.state.poll_challenge(c.challenge_id, "nathan")[0], "denied")

        self.clock.advance(15)
        c2, status, _ = self.state.start_challenge("nathan", "/", "203.0.113.5", "Firefox Linux")
        self.assertEqual(status, 200)
        assert c2 is not None
        self.clock.advance(121)
        self.assertIsNone(self.state.handle_ha_action(f"pp_approve_{c2.callback_token}"))
        self.assertEqual(self.state.poll_challenge(c2.challenge_id, "nathan")[0], "expired")

    def test_rate_limit_per_user(self) -> None:
        c1, s1, _ = self.state.start_challenge("nathan", "/", "203.0.113.5", "Chrome Windows")
        self.assertEqual(s1, 200)
        assert c1 is not None
        c2, s2, _ = self.state.start_challenge("nathan", "/", "203.0.113.5", "Chrome Windows")
        self.assertIsNone(c2)
        self.assertEqual(s2, 429)


class HttpIntegrationTest(unittest.TestCase):
    def setUp(self) -> None:
        self.ha_requests: list[tuple[str, str, dict[str, object]]] = []
        ha_requests = self.ha_requests

        class FakeHA(BaseHTTPRequestHandler):
            def log_message(self, fmt: str, *args: object) -> None:
                pass

            def do_POST(self) -> None:  # noqa: N802
                length = int(self.headers.get("Content-Length", "0"))
                body = json.loads(self.rfile.read(length).decode("utf-8"))
                ha_requests.append((self.path, self.headers.get("Authorization", ""), body))
                self.send_response(200)
                self.end_headers()
                self.wfile.write(b"[]")

        self.ha_server = ThreadingHTTPServer(("127.0.0.1", 0), FakeHA)
        self.ha_port = self.ha_server.server_address[1]
        self.ha_thread = threading.Thread(target=self.ha_server.serve_forever, daemon=True)
        self.ha_thread.start()

        self.tmpdir = tempfile.TemporaryDirectory()
        token_path = Path(self.tmpdir.name) / "ha-token"
        token_path.write_text("test-ha-token\n", encoding="utf-8")

        self.cfg = mod.Config(
            ha_url=f"http://127.0.0.1:{self.ha_port}",
            ha_token_file=str(token_path),
            secure_cookie=False,
        )
        self.state = mod.AuthState(self.cfg, session_key=b"b" * 64)
        self.server = ThreadingHTTPServer(("127.0.0.1", 0), mod.make_handler(self.state))
        self.port = self.server.server_address[1]
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()

    def tearDown(self) -> None:
        self.server.shutdown()
        self.server.server_close()
        self.ha_server.shutdown()
        self.ha_server.server_close()
        self.tmpdir.cleanup()

    def _req(
        self,
        method: str,
        path: str,
        headers: dict[str, str] | None = None,
        data: dict[str, object] | None = None,
    ) -> tuple[int, dict[str, str], bytes]:
        url = f"http://127.0.0.1:{self.port}{path}"
        body = json.dumps(data).encode("utf-8") if data is not None else None
        req_headers = dict(headers or {})
        if body is not None:
            req_headers.setdefault("Content-Type", "application/json")
        req = urllib.request.Request(url, data=body, headers=req_headers, method=method)

        class NoRedirect(urllib.request.HTTPRedirectHandler):
            def redirect_request(self, req, fp, code, msg, hdrs, newurl):  # type: ignore[no-untyped-def]
                return None

        opener = urllib.request.build_opener(NoRedirect())
        try:
            with opener.open(req, timeout=5) as resp:
                return resp.status, {k.lower(): v for k, v in resp.headers.items()}, resp.read()
        except urllib.error.HTTPError as err:
            return err.code, {k.lower(): v for k, v in err.headers.items()}, err.read()

    def test_full_http_flow_per_user(self) -> None:
        # Unauthenticated check -> 403
        st, _, _ = self._req("GET", "/check", headers={"X-Auth-User": "femke"})
        self.assertEqual(st, 403)

        # Redirect for HTML vs API
        st, hdrs, _ = self._req("GET", "/redirect", headers={"Accept": "text/html", "X-Original-URI": "/library?x=1&y=2"})
        self.assertEqual(st, 302)
        self.assertEqual(hdrs["location"], "/_pp_auth/login?next=%2Flibrary%3Fx%3D1%26y%3D2")
        st, _, _ = self._req("GET", "/redirect", headers={"Accept": "application/json", "X-Original-URI": "/api/v1/photos"})
        self.assertEqual(st, 403)

        # Unknown Basic Auth user blocked on login and start
        st, _, _ = self._req("GET", "/login", headers={"X-Auth-User": "wesley"})
        self.assertEqual(st, 403)
        st, _, _ = self._req("POST", "/start", headers={"X-Auth-User": "wesley"}, data={"next": "/"})
        self.assertEqual(st, 403)

        # Cross-site start blocked
        st, _, _ = self._req(
            "POST",
            "/start",
            headers={"Sec-Fetch-Site": "cross-site", "X-Auth-User": "femke"},
            data={"next": "/"},
        )
        self.assertEqual(st, 403)

        # Femke login page mentions Femke
        st, _, raw = self._req("GET", "/login?next=%2Flibrary", headers={"X-Auth-User": "femke"})
        self.assertEqual(st, 200)
        self.assertIn(b"Femke's phone", raw)

        # Start for Nathan sends to Nathan's phone
        st, hdrs, raw = self._req(
            "POST",
            "/start",
            headers={
                "Sec-Fetch-Site": "same-origin",
                "X-Auth-User": "nathan",
                "X-Real-IP": "198.51.100.7",
                "User-Agent": "Chrome/130 Windows",
            },
            data={"next": "/library"},
        )
        self.assertEqual(st, 200)
        start_data = json.loads(raw)
        pending_cookie = hdrs["set-cookie"].split(";", 1)[0]
        self.assertEqual(len(self.ha_requests), 1)
        ha_path, ha_auth, ha_body = self.ha_requests[0]
        self.assertEqual(ha_path, "/api/services/notify/mobile_app_nphone_p10pro")
        self.assertEqual(ha_auth, "Bearer test-ha-token")
        actions = ha_body["data"]["actions"]  # type: ignore[index]
        approve_action = actions[0]["action"]
        self.assertIn(start_data["code"], ha_body["title"])  # type: ignore[operator]

        # Approve via HA callback
        st, _, raw = self._req("POST", "/ha-callback", data={"action": approve_action})
        self.assertEqual(st, 200)
        self.assertEqual(json.loads(raw)["result"], "approved")

        # Poll returns session cookie bound to Nathan
        st, hdrs, raw = self._req(
            "GET",
            "/status",
            headers={"Cookie": pending_cookie, "X-Auth-User": "nathan"},
        )
        self.assertEqual(st, 200)
        self.assertEqual(json.loads(raw), {"status": "approved", "next": "/library"})
        cookie_val = ""
        for part in hdrs["set-cookie"].split(","):
            if "pp_ha_auth=" in part:
                cookie_val = part.strip().split(";", 1)[0]
        self.assertTrue(cookie_val.startswith("pp_ha_auth="))

        # Check passes for Nathan, fails for Femke
        st, _, _ = self._req("GET", "/check", headers={"Cookie": cookie_val, "X-Auth-User": "nathan"})
        self.assertEqual(st, 200)
        st, _, _ = self._req("GET", "/check", headers={"Cookie": cookie_val, "X-Auth-User": "femke"})
        self.assertEqual(st, 403)


if __name__ == "__main__":
    unittest.main()
