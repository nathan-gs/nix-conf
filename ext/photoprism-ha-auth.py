#!/usr/bin/env python3
"""Local auth_request + Home Assistant push-approval 2FA daemon for PhotoPrism."""

from __future__ import annotations

import argparse
import base64
import dataclasses
import hashlib
import hmac
import html
import json
import logging
import os
import re
import secrets
import signal
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Callable

LOG = logging.getLogger("photoprism-ha-auth")

SESSION_COOKIE = "pp_ha_auth"
PENDING_COOKIE = "pp_ha_pending"
ACTION_APPROVE_PREFIX = "pp_approve_"
ACTION_DENY_PREFIX = "pp_deny_"
ACTION_RE = re.compile(r"^pp_(approve|deny)_([0-9a-f]{32})$")

DEFAULT_USER_TARGETS = {
    "nathan": "mobile_app_nphone_p10pro",
    "nathan@nathan.gs": "mobile_app_nphone_p10pro",
    "femke": "mobile_app_fphone",
}


@dataclasses.dataclass
class Challenge:
    challenge_id: str
    callback_token: str
    user: str
    notify_service: str
    code: str
    next_url: str
    client_ip: str
    device: str
    created_at: float
    expires_at: float
    status: str = "pending"  # pending | approved | denied


@dataclasses.dataclass
class Config:
    listen_host: str = "127.0.0.1"
    listen_port: int = 2349
    ha_url: str = "http://127.0.0.1:8123"
    user_targets: dict[str, str] = dataclasses.field(
        default_factory=lambda: dict(DEFAULT_USER_TARGETS)
    )
    ha_token_file: str = "/var/lib/photoprism-ha-auth/ha-token"
    session_key_file: str = "/var/lib/photoprism-ha-auth/session.key"
    session_ttl_seconds: int = 86400
    challenge_ttl_seconds: int = 120
    min_push_interval_seconds: float = 10.0
    max_pushes_per_window: int = 5
    max_global_pushes_per_window: int = 10
    push_window_seconds: float = 300.0
    max_pending_challenges: int = 8
    cookie_prefix: str = "/_pp_auth"
    notification_tag: str = "photoprism_2fa"
    secure_cookie: bool = True


def sanitize_header_text(raw: str | None, max_len: int = 120) -> str:
    if not raw:
        return ""
    cleaned = "".join(ch if 32 <= ord(ch) < 127 else " " for ch in raw)
    cleaned = " ".join(cleaned.split())
    return cleaned[:max_len]


def normalize_user(raw: str | None) -> str:
    return sanitize_header_text(raw, 128).lower()


def display_user_name(user: str) -> str:
    base = user.split("@", 1)[0].strip()
    return base.capitalize() if base else "your"


def sanitize_next(raw: str | None) -> str:
    if not raw:
        return "/"
    if any(ord(ch) < 32 or ord(ch) == 127 for ch in raw):
        return "/"
    if not raw.startswith("/") or raw.startswith("//") or "\\" in raw:
        return "/"
    if raw.startswith("/_pp_auth"):
        return "/"
    return raw


def describe_user_agent(ua: str | None) -> str:
    text = sanitize_header_text(ua, 300)
    if not text:
        return "unknown browser"

    browser = "Browser"
    for needle, label in (
        ("Edg/", "Edge"),
        ("OPR/", "Opera"),
        ("Firefox/", "Firefox"),
        ("Chrome/", "Chrome"),
        ("Chromium/", "Chromium"),
        ("Safari/", "Safari"),
    ):
        if needle in text:
            browser = label
            break

    os_name = ""
    for needle, label in (
        ("Windows", "Windows"),
        ("CrOS", "ChromeOS"),
        ("iPhone", "iPhone"),
        ("iPad", "iPad"),
        ("Android", "Android"),
        ("Mac OS X", "macOS"),
        ("Macintosh", "macOS"),
        ("Linux", "Linux"),
    ):
        if needle in text:
            os_name = label
            break

    return f"{browser} on {os_name}" if os_name else browser


def parse_cookies(header_value: str | None) -> dict[str, str]:
    cookies: dict[str, str] = {}
    if not header_value:
        return cookies
    for part in header_value.split(";"):
        if "=" not in part:
            continue
        k, v = part.split("=", 1)
        k = k.strip()
        if k:
            cookies[k] = v.strip()
    return cookies


def format_duration(seconds: int) -> str:
    if seconds % 3600 == 0:
        hours = seconds // 3600
        return "1 hour" if hours == 1 else f"{hours} hours"
    if seconds % 60 == 0:
        mins = seconds // 60
        return "1 minute" if mins == 1 else f"{mins} minutes"
    return f"{seconds} seconds"


def _b64_encode(value: str) -> str:
    return base64.urlsafe_b64encode(value.encode("utf-8")).rstrip(b"=").decode("ascii")


def _b64_decode(value: str) -> str | None:
    try:
        padded = value + "=" * (-len(value) % 4)
        return base64.urlsafe_b64decode(padded.encode("ascii")).decode("utf-8")
    except Exception:  # noqa: BLE001
        return None


def load_or_create_session_key(path_str: str) -> bytes:
    path = Path(path_str)
    if path.exists():
        data = path.read_bytes().strip()
        if len(data) >= 32:
            return data
        raise RuntimeError(f"Session key file {path} is too short (<32 bytes)")

    path.parent.mkdir(parents=True, exist_ok=True)
    key = secrets.token_hex(32).encode("ascii")
    try:
        fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    except FileExistsError:
        return path.read_bytes().strip()
    with os.fdopen(fd, "wb") as f:
        f.write(key + b"\n")
    return key


def load_ha_token(path_str: str) -> str | None:
    path = Path(path_str)
    try:
        token = path.read_text(encoding="utf-8").strip()
    except FileNotFoundError:
        return None
    return token or None


class MissingTokenError(RuntimeError):
    pass


class AuthState:
    def __init__(
        self,
        config: Config,
        session_key: bytes,
        notifier: Callable[[Challenge], None] | None = None,
        clock: Callable[[], float] = time.time,
    ) -> None:
        self.config = config
        self.user_targets = {
            normalize_user(k): v.strip()
            for k, v in config.user_targets.items()
            if normalize_user(k) and v.strip()
        }
        self.session_key = session_key
        self.notifier = notifier or self._send_ha_notification
        self.clock = clock
        self._lock = threading.Lock()
        self._challenges: dict[str, Challenge] = {}
        self._user_push_times: dict[str, list[float]] = {}
        self._global_push_times: list[float] = []
        self._last_attempt_time: dict[str, float] = {}

    def target_for_user(self, raw_user: str | None) -> tuple[str, str | None]:
        user = normalize_user(raw_user)
        if not user:
            return "", None
        return user, self.user_targets.get(user)

    # --- Session cookies (bound to Basic Auth user) ---

    def make_session_token(self, user: str) -> str:
        norm_user = normalize_user(user)
        now = int(self.clock())
        exp = now + self.config.session_ttl_seconds
        user_b64 = _b64_encode(norm_user)
        nonce = secrets.token_hex(12)
        payload = f"v2.{now}.{exp}.{user_b64}.{nonce}"
        sig = hmac.new(self.session_key, payload.encode("ascii"), hashlib.sha256).hexdigest()
        return f"{payload}.{sig}"

    def verify_session_token(self, token: str | None, expected_user: str | None) -> bool:
        norm_expected = normalize_user(expected_user)
        if not token or not norm_expected:
            return False
        parts = token.split(".")
        if len(parts) != 6 or parts[0] != "v2":
            return False
        _, iat_s, exp_s, user_b64, nonce, sig = parts
        if not (iat_s.isdigit() and exp_s.isdigit() and user_b64 and len(nonce) == 24 and len(sig) == 64):
            return False
        payload = f"v2.{iat_s}.{exp_s}.{user_b64}.{nonce}"
        expected = hmac.new(self.session_key, payload.encode("ascii"), hashlib.sha256).hexdigest()
        if not hmac.compare_digest(sig, expected):
            return False
        token_user = _b64_decode(user_b64)
        if token_user is None or not hmac.compare_digest(token_user, norm_expected):
            return False
        now = int(self.clock())
        iat = int(iat_s)
        exp = int(exp_s)
        return iat <= now + 60 and now < exp

    # --- Challenges ---

    def _prune_locked(self, now: float) -> None:
        expired = [cid for cid, c in self._challenges.items() if c.expires_at <= now]
        for cid in expired:
            del self._challenges[cid]
        cutoff = now - self.config.push_window_seconds
        self._global_push_times = [t for t in self._global_push_times if t > cutoff]
        for u in list(self._user_push_times):
            kept = [t for t in self._user_push_times[u] if t > cutoff]
            if kept:
                self._user_push_times[u] = kept
            else:
                del self._user_push_times[u]

    def get_pending_for_browser(self, challenge_id: str | None, expected_user: str | None) -> Challenge | None:
        norm_user = normalize_user(expected_user)
        if not challenge_id or not norm_user:
            return None
        now = self.clock()
        with self._lock:
            self._prune_locked(now)
            c = self._challenges.get(challenge_id)
            if c and c.status == "pending" and hmac.compare_digest(c.user, norm_user):
                return c
            return None

    def start_challenge(
        self,
        raw_user: str | None,
        next_url: str,
        client_ip: str,
        user_agent: str,
    ) -> tuple[Challenge | None, int, str]:
        user, notify_service = self.target_for_user(raw_user)
        if not user or not notify_service:
            return (
                None,
                HTTPStatus.FORBIDDEN,
                "No Home Assistant approval device is configured for this account.",
            )

        safe_next = sanitize_next(next_url)
        safe_ip = sanitize_header_text(client_ip, 64) or "unknown IP"
        device = describe_user_agent(user_agent)
        now = self.clock()

        with self._lock:
            self._prune_locked(now)
            user_times = self._user_push_times.get(user, [])
            if user_times:
                since_last = now - user_times[-1]
                if since_last < self.config.min_push_interval_seconds:
                    wait = int(self.config.min_push_interval_seconds - since_last) + 1
                    return None, HTTPStatus.TOO_MANY_REQUESTS, f"Please wait {wait}s before requesting another notification."
            if len(user_times) >= self.config.max_pushes_per_window:
                return None, HTTPStatus.TOO_MANY_REQUESTS, "Too many approval requests. Please try again in a few minutes."
            if len(self._global_push_times) >= self.config.max_global_pushes_per_window:
                return None, HTTPStatus.TOO_MANY_REQUESTS, "Too many approval requests right now. Please try again in a few minutes."
            last_attempt = self._last_attempt_time.get(user, 0.0)
            if last_attempt and (now - last_attempt) < 2.0:
                return None, HTTPStatus.TOO_MANY_REQUESTS, "Please wait a moment before retrying."
            self._last_attempt_time[user] = now

            challenge = Challenge(
                challenge_id=secrets.token_urlsafe(16),
                callback_token=secrets.token_hex(16),
                user=user,
                notify_service=notify_service,
                code=f"{secrets.randbelow(100):02d}",
                next_url=safe_next,
                client_ip=safe_ip,
                device=device,
                created_at=now,
                expires_at=now + self.config.challenge_ttl_seconds,
            )

        try:
            self.notifier(challenge)
        except MissingTokenError as exc:
            LOG.error("HA token unavailable: %s", exc)
            return None, HTTPStatus.SERVICE_UNAVAILABLE, str(exc)
        except Exception as exc:  # noqa: BLE001
            LOG.exception("Failed to send HA notification: %s", exc)
            return None, HTTPStatus.BAD_GATEWAY, "Could not reach Home Assistant. Please try again shortly."

        with self._lock:
            now2 = self.clock()
            self._prune_locked(now2)
            while len(self._challenges) >= self.config.max_pending_challenges:
                oldest_id = min(self._challenges, key=lambda cid: self._challenges[cid].created_at)
                del self._challenges[oldest_id]
            self._challenges[challenge.challenge_id] = challenge
            self._user_push_times.setdefault(user, []).append(now2)
            self._global_push_times.append(now2)

        LOG.info(
            "Sent HA approval challenge user=%s target=notify.%s code=%s ip=%s device=%s",
            challenge.user,
            challenge.notify_service,
            challenge.code,
            challenge.client_ip,
            challenge.device,
        )
        return challenge, HTTPStatus.OK, ""

    def handle_ha_action(self, action: str) -> str | None:
        m = ACTION_RE.match(action or "")
        if not m:
            return None
        verb, token = m.group(1), m.group(2)
        now = self.clock()
        matched: Challenge | None = None
        with self._lock:
            self._prune_locked(now)
            for c in self._challenges.values():
                if hmac.compare_digest(c.callback_token, token) and c.status == "pending":
                    matched = c
            if matched is None:
                return None
            matched.status = "approved" if verb == "approve" else "denied"
            result = matched.status
        LOG.info(
            "HA callback %s challenge user=%s code=%s ip=%s",
            result,
            matched.user,
            matched.code,
            matched.client_ip,
        )
        return result

    def poll_challenge(self, challenge_id: str | None, expected_user: str | None) -> tuple[str, Challenge | None]:
        norm_user = normalize_user(expected_user)
        if not challenge_id or not norm_user:
            return "expired", None
        now = self.clock()
        with self._lock:
            self._prune_locked(now)
            c = self._challenges.get(challenge_id)
            if c is None or not hmac.compare_digest(c.user, norm_user):
                return "expired", None
            if c.status == "pending":
                return "pending", c
            del self._challenges[challenge_id]
            return c.status, c

    def _send_ha_notification(self, challenge: Challenge) -> None:
        token = load_ha_token(self.config.ha_token_file)
        if not token:
            raise MissingTokenError(
                f"Home Assistant token file ({self.config.ha_token_file}) is missing or empty."
            )
        url = f"{self.config.ha_url.rstrip('/')}/api/services/notify/{challenge.notify_service}"
        payload = {
            "title": f"PhotoPrism login (code {challenge.code})",
            "message": (
                f"{display_user_name(challenge.user)} ({challenge.device}) from {challenge.client_ip}. "
                f"Tap Approve only if code {challenge.code} matches the screen."
            ),
            "data": {
                "tag": f"{self.config.notification_tag}_{challenge.user.split('@', 1)[0]}",
                "ttl": 0,
                "priority": "high",
                "actions": [
                    {
                        "action": f"{ACTION_APPROVE_PREFIX}{challenge.callback_token}",
                        "title": f"Approve ({challenge.code})",
                    },
                    {
                        "action": f"{ACTION_DENY_PREFIX}{challenge.callback_token}",
                        "title": "Deny",
                    },
                ],
            },
        }
        req = urllib.request.Request(
            url,
            data=json.dumps(payload).encode("utf-8"),
            method="POST",
            headers={
                "Authorization": f"Bearer {token}",
                "Content-Type": "application/json",
            },
        )
        with urllib.request.urlopen(req, timeout=10) as resp:
            if resp.status < 200 or resp.status >= 300:
                raise RuntimeError(f"HA notify returned HTTP {resp.status}")


def render_login_page(
    next_url: str,
    user: str,
    has_target: bool,
    pending: Challenge | None,
    now: float,
    session_ttl_seconds: int = 86400,
) -> bytes:
    safe_next_attr = html.escape(next_url, quote=True)
    duration_text = html.escape(format_duration(session_ttl_seconds))
    who = html.escape(display_user_name(user))
    initial_state = {
        "next": next_url,
        "hasTarget": has_target,
        "who": display_user_name(user),
        "pending": (
            {
                "code": pending.code,
                "remaining": max(0, int(pending.expires_at - now)),
            }
            if pending
            else None
        ),
    }
    initial_json = json.dumps(initial_state).replace("</", "<\\/")
    page = f"""<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>PhotoPrism — Approval Required</title>
  <style>
    :root {{
      color-scheme: light dark;
      --bg: #f4f5f7;
      --card: #ffffff;
      --text: #111827;
      --muted: #4b5563;
      --border: #e5e7eb;
      --accent: #2563eb;
      --accent-hover: #1d4ed8;
      --danger: #b91c1c;
      --code-bg: #eff6ff;
      --code-text: #1e3a8a;
    }}
    @media (prefers-color-scheme: dark) {{
      :root {{
        --bg: #0f172a;
        --card: #1e293b;
        --text: #f1f5f9;
        --muted: #94a3b8;
        --border: #334155;
        --accent: #3b82f6;
        --accent-hover: #60a5fa;
        --danger: #f87171;
        --code-bg: #172554;
        --code-text: #dbeafe;
      }}
    }}
    * {{ box-sizing: border-box; }}
    body {{
      margin: 0;
      min-height: 100vh;
      display: grid;
      place-items: center;
      padding: 1.5rem;
      font-family: system-ui, -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif;
      background: var(--bg);
      color: var(--text);
    }}
    .card {{
      width: 100%;
      max-width: 24rem;
      background: var(--card);
      border: 1px solid var(--border);
      border-radius: 14px;
      padding: 1.75rem;
      box-shadow: 0 8px 30px rgba(0, 0, 0, 0.08);
      text-align: center;
    }}
    h1 {{
      margin: 0 0 0.5rem;
      font-size: 1.35rem;
      font-weight: 650;
    }}
    p {{
      margin: 0.5rem 0;
      font-size: 0.95rem;
      line-height: 1.45;
      color: var(--muted);
    }}
    .code {{
      display: inline-block;
      margin: 1rem 0 0.5rem;
      padding: 0.5rem 1.25rem;
      border-radius: 10px;
      background: var(--code-bg);
      color: var(--code-text);
      font-size: 2.25rem;
      font-weight: 700;
      letter-spacing: 0.18em;
      font-variant-numeric: tabular-nums;
    }}
    button {{
      margin-top: 1.1rem;
      width: 100%;
      padding: 0.7rem 1rem;
      border: 0;
      border-radius: 10px;
      background: var(--accent);
      color: #ffffff;
      font-size: 0.95rem;
      font-weight: 600;
      cursor: pointer;
    }}
    button:hover {{ background: var(--accent-hover); }}
    button:disabled {{ opacity: 0.65; cursor: default; }}
    .error {{ color: var(--danger); margin-top: 0.75rem; font-size: 0.9rem; }}
    .timer {{ font-size: 0.85rem; margin-top: 0.25rem; font-variant-numeric: tabular-nums; }}
    .hidden {{ display: none; }}
  </style>
</head>
<body>
  <main class="card" data-next="{safe_next_attr}">
    <h1>PhotoPrism approval</h1>

    <section id="view-idle">
      <p>Send a Home Assistant approval notification to {who}'s phone to unlock access for {duration_text}.</p>
      <button id="btn-send" type="button">Send approval request</button>
    </section>

    <section id="view-waiting" class="hidden">
      <p>Check the notification on {who}'s phone and approve if the code matches:</p>
      <div class="code" id="code-value">--</div>
      <p class="timer" id="timer-text"></p>
      <p>No prompt after tapping Approve? Check that WireGuard is connected on the phone.</p>
    </section>

    <section id="view-error" class="hidden">
      <p class="error" id="error-text"></p>
      <button id="btn-retry" type="button">Try again</button>
    </section>

    <section id="view-unconfigured" class="hidden">
      <p class="error">No Home Assistant approval device is configured for this account.</p>
    </section>
  </main>

  <script>
    const STATE = {initial_json};
    const idleEl = document.getElementById("view-idle");
    const waitingEl = document.getElementById("view-waiting");
    const errorEl = document.getElementById("view-error");
    const unconfiguredEl = document.getElementById("view-unconfigured");
    const codeEl = document.getElementById("code-value");
    const timerEl = document.getElementById("timer-text");
    const errorTextEl = document.getElementById("error-text");
    const sendBtn = document.getElementById("btn-send");
    const retryBtn = document.getElementById("btn-retry");

    let pollTimer = null;
    let countdownTimer = null;
    let remaining = 0;

    function show(section) {{
      idleEl.classList.add("hidden");
      waitingEl.classList.add("hidden");
      errorEl.classList.add("hidden");
      unconfiguredEl.classList.add("hidden");
      section.classList.remove("hidden");
    }}

    function stopTimers() {{
      if (pollTimer) {{ clearTimeout(pollTimer); pollTimer = null; }}
      if (countdownTimer) {{ clearInterval(countdownTimer); countdownTimer = null; }}
    }}

    function showError(msg) {{
      stopTimers();
      errorTextEl.textContent = msg;
      show(errorEl);
    }}

    function updateTimer() {{
      if (remaining <= 0) {{
        timerEl.textContent = "Expiring…";
      }} else {{
        timerEl.textContent = `Waiting for approval (${{remaining}}s left)`;
      }}
    }}

    async function pollStatus() {{
      try {{
        const res = await fetch("/_pp_auth/status", {{ cache: "no-store" }});
        const data = await res.json();
        if (data.status === "approved") {{
          stopTimers();
          window.location.replace(data.next || STATE.next || "/");
          return;
        }}
        if (data.status === "denied") {{
          showError("Approval request was denied.");
          return;
        }}
        if (data.status === "expired") {{
          showError(`Approval request expired. Make sure WireGuard is connected on ${{STATE.who}}'s phone and try again.`);
          return;
        }}
        if (typeof data.remaining === "number") {{
          remaining = data.remaining;
          updateTimer();
        }}
      }} catch (_err) {{
        // Keep polling on transient network blips.
      }}
      pollTimer = setTimeout(pollStatus, 1500);
    }}

    function enterWaiting(code, secs) {{
      stopTimers();
      codeEl.textContent = code;
      remaining = secs;
      updateTimer();
      show(waitingEl);
      countdownTimer = setInterval(() => {{
        remaining = Math.max(0, remaining - 1);
        updateTimer();
      }}, 1000);
      pollTimer = setTimeout(pollStatus, 1000);
    }}

    async function startRequest(btn) {{
      btn.disabled = true;
      try {{
        const res = await fetch("/_pp_auth/start", {{
          method: "POST",
          headers: {{ "Content-Type": "application/json" }},
          body: JSON.stringify({{ next: STATE.next }}),
        }});
        const data = await res.json().catch(() => ({{}}));
        if (!res.ok) {{
          showError(data.error || "Could not send approval request.");
          return;
        }}
        enterWaiting(data.code, data.remaining || 120);
      }} catch (_err) {{
        showError("Network error while sending approval request.");
      }} finally {{
        btn.disabled = false;
      }}
    }}

    sendBtn.addEventListener("click", () => startRequest(sendBtn));
    retryBtn.addEventListener("click", () => startRequest(retryBtn));

    if (!STATE.hasTarget) {{
      show(unconfiguredEl);
    }} else if (STATE.pending) {{
      enterWaiting(STATE.pending.code, STATE.pending.remaining);
    }}
  </script>
</body>
</html>
"""
    return page.encode("utf-8")


def make_handler(state: AuthState) -> type[BaseHTTPRequestHandler]:
    class Handler(BaseHTTPRequestHandler):
        def log_message(self, fmt: str, *args: object) -> None:
            LOG.debug("%s - %s", self.client_address[0], fmt % args)

        def _cookie_flags(self, path: str, max_age: int) -> str:
            parts = [f"Path={path}", f"Max-Age={max_age}", "HttpOnly", "SameSite=Strict"]
            if state.config.secure_cookie:
                parts.append("Secure")
            return "; ".join(parts)

        def _send_bytes(
            self,
            status: int,
            body: bytes,
            content_type: str,
            extra_headers: list[tuple[str, str]] | None = None,
        ) -> None:
            self.send_response(status)
            self.send_header("Content-Type", content_type)
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Cache-Control", "no-store")
            if extra_headers:
                for k, v in extra_headers:
                    self.send_header(k, v)
            self.end_headers()
            if self.command != "HEAD":
                self.wfile.write(body)

        def _send_json(
            self,
            status: int,
            payload: dict[str, object],
            extra_headers: list[tuple[str, str]] | None = None,
        ) -> None:
            self._send_bytes(
                status,
                json.dumps(payload).encode("utf-8"),
                "application/json; charset=utf-8",
                extra_headers=extra_headers,
            )

        def _read_json_body(self) -> dict[str, object] | None:
            raw_len = self.headers.get("Content-Length", "0")
            try:
                length = int(raw_len)
            except ValueError:
                return None
            if length < 0 or length > 4096:
                return None
            if length == 0:
                return {}
            data = self.rfile.read(length)
            try:
                parsed = json.loads(data.decode("utf-8"))
            except (UnicodeDecodeError, json.JSONDecodeError):
                return None
            return parsed if isinstance(parsed, dict) else None

        def _cookies(self) -> dict[str, str]:
            return parse_cookies(self.headers.get("Cookie"))

        def _auth_user(self) -> str:
            return normalize_user(self.headers.get("X-Auth-User"))

        def do_GET(self) -> None:  # noqa: N802
            parsed = urllib.parse.urlsplit(self.path)
            path = parsed.path

            if path == "/check":
                token = self._cookies().get(SESSION_COOKIE)
                user = self._auth_user()
                if state.verify_session_token(token, user):
                    self._send_bytes(HTTPStatus.OK, b"", "text/plain")
                else:
                    self._send_bytes(HTTPStatus.FORBIDDEN, b"", "text/plain")
                return

            if path == "/redirect":
                orig = self.headers.get("X-Original-URI", "/")
                accept = self.headers.get("Accept", "")
                if "text/html" in accept.lower():
                    target = "/_pp_auth/login?next=" + urllib.parse.quote(sanitize_next(orig), safe="")
                    self._send_bytes(
                        HTTPStatus.FOUND,
                        b"",
                        "text/plain",
                        extra_headers=[("Location", target)],
                    )
                else:
                    self._send_json(HTTPStatus.FORBIDDEN, {"error": "2fa_required"})
                return

            if path == "/login":
                qs = urllib.parse.parse_qs(parsed.query)
                next_url = sanitize_next(qs.get("next", ["/"])[0])
                user, notify_service = state.target_for_user(self._auth_user())
                cookies = self._cookies()
                if user and state.verify_session_token(cookies.get(SESSION_COOKIE), user):
                    self._send_bytes(
                        HTTPStatus.FOUND,
                        b"",
                        "text/plain",
                        extra_headers=[("Location", next_url)],
                    )
                    return
                pending = state.get_pending_for_browser(cookies.get(PENDING_COOKIE), user)
                body = render_login_page(
                    next_url,
                    user,
                    notify_service is not None,
                    pending,
                    state.clock(),
                    state.config.session_ttl_seconds,
                )
                status = HTTPStatus.OK if notify_service is not None else HTTPStatus.FORBIDDEN
                self._send_bytes(status, body, "text/html; charset=utf-8")
                return

            if path == "/status":
                user = self._auth_user()
                pending_id = self._cookies().get(PENDING_COOKIE)
                status, challenge = state.poll_challenge(pending_id, user)
                if status == "pending" and challenge is not None:
                    self._send_json(
                        HTTPStatus.OK,
                        {
                            "status": "pending",
                            "code": challenge.code,
                            "remaining": max(0, int(challenge.expires_at - state.clock())),
                        },
                    )
                    return
                clear_pending = (
                    "Set-Cookie",
                    f"{PENDING_COOKIE}=; {self._cookie_flags(state.config.cookie_prefix, 0)}",
                )
                if status == "approved" and challenge is not None:
                    sess_tok = state.make_session_token(challenge.user)
                    set_session = (
                        "Set-Cookie",
                        f"{SESSION_COOKIE}={sess_tok}; {self._cookie_flags('/', state.config.session_ttl_seconds)}",
                    )
                    self._send_json(
                        HTTPStatus.OK,
                        {"status": "approved", "next": challenge.next_url},
                        extra_headers=[clear_pending, set_session],
                    )
                    return
                self._send_json(
                    HTTPStatus.OK,
                    {"status": status},
                    extra_headers=[clear_pending],
                )
                return

            if path == "/health":
                self._send_json(HTTPStatus.OK, {"ok": True})
                return

            self._send_json(HTTPStatus.NOT_FOUND, {"error": "not_found"})

        def do_POST(self) -> None:  # noqa: N802
            parsed = urllib.parse.urlsplit(self.path)
            path = parsed.path

            if path == "/start":
                fetch_site = self.headers.get("Sec-Fetch-Site", "")
                if fetch_site and fetch_site not in ("same-origin", "none"):
                    self._send_json(HTTPStatus.FORBIDDEN, {"error": "Cross-site requests are blocked."})
                    return
                body = self._read_json_body()
                if body is None:
                    self._send_json(HTTPStatus.BAD_REQUEST, {"error": "Invalid request body."})
                    return
                raw_next = body.get("next")
                next_url = raw_next if isinstance(raw_next, str) else "/"
                client_ip = self.headers.get("X-Real-IP") or self.client_address[0]
                user_agent = self.headers.get("User-Agent", "")
                challenge, http_status, err = state.start_challenge(
                    self._auth_user(),
                    next_url,
                    client_ip,
                    user_agent,
                )
                if challenge is None:
                    self._send_json(http_status, {"error": err})
                    return
                set_pending = (
                    "Set-Cookie",
                    f"{PENDING_COOKIE}={challenge.challenge_id}; {self._cookie_flags(state.config.cookie_prefix, state.config.challenge_ttl_seconds)}",
                )
                self._send_json(
                    HTTPStatus.OK,
                    {
                        "code": challenge.code,
                        "remaining": max(0, int(challenge.expires_at - state.clock())),
                    },
                    extra_headers=[set_pending],
                )
                return

            if path == "/ha-callback":
                body = self._read_json_body()
                if body is None:
                    self._send_json(HTTPStatus.BAD_REQUEST, {"ok": False, "error": "invalid_json"})
                    return
                action = body.get("action")
                if not isinstance(action, str):
                    self._send_json(HTTPStatus.BAD_REQUEST, {"ok": False, "error": "missing_action"})
                    return
                result = state.handle_ha_action(action)
                if result is None:
                    self._send_json(HTTPStatus.NOT_FOUND, {"ok": False, "error": "unknown_or_expired"})
                    return
                self._send_json(HTTPStatus.OK, {"ok": True, "result": result})
                return

            self._send_json(HTTPStatus.NOT_FOUND, {"error": "not_found"})

    return Handler


def parse_args(argv: list[str] | None = None) -> Config:
    p = argparse.ArgumentParser(description="PhotoPrism HA push-approval 2FA daemon")
    p.add_argument("--host", default=os.environ.get("PP_AUTH_HOST", "127.0.0.1"))
    p.add_argument("--port", type=int, default=int(os.environ.get("PP_AUTH_PORT", "2349")))
    p.add_argument("--ha-url", default=os.environ.get("PP_AUTH_HA_URL", "http://127.0.0.1:8123"))
    p.add_argument(
        "--user-targets-json",
        default=os.environ.get("PP_AUTH_USER_TARGETS_JSON", ""),
        help="JSON object mapping Basic Auth usernames to HA notify.* service names.",
    )
    p.add_argument("--ha-token-file", default=os.environ.get("PP_AUTH_HA_TOKEN_FILE", "/var/lib/photoprism-ha-auth/ha-token"))
    p.add_argument("--session-key-file", default=os.environ.get("PP_AUTH_SESSION_KEY_FILE", "/var/lib/photoprism-ha-auth/session.key"))
    p.add_argument("--session-ttl", type=int, default=int(os.environ.get("PP_AUTH_SESSION_TTL", "86400")))
    p.add_argument("--challenge-ttl", type=int, default=int(os.environ.get("PP_AUTH_CHALLENGE_TTL", "120")))
    args = p.parse_args(argv)

    user_targets = dict(DEFAULT_USER_TARGETS)
    if args.user_targets_json:
        parsed = json.loads(args.user_targets_json)
        if not isinstance(parsed, dict) or not all(
            isinstance(k, str) and isinstance(v, str) for k, v in parsed.items()
        ):
            raise SystemExit("--user-targets-json must be a JSON object of string->string")
        user_targets = parsed

    return Config(
        listen_host=args.host,
        listen_port=args.port,
        ha_url=args.ha_url,
        user_targets=user_targets,
        ha_token_file=args.ha_token_file,
        session_key_file=args.session_key_file,
        session_ttl_seconds=args.session_ttl,
        challenge_ttl_seconds=args.challenge_ttl,
    )


def main(argv: list[str] | None = None) -> int:
    logging.basicConfig(
        level=os.environ.get("PP_AUTH_LOG_LEVEL", "INFO"),
        format="%(levelname)s %(name)s: %(message)s",
    )
    cfg = parse_args(argv)
    session_key = load_or_create_session_key(cfg.session_key_file)
    state = AuthState(cfg, session_key)
    server = ThreadingHTTPServer((cfg.listen_host, cfg.listen_port), make_handler(state))

    def _shutdown(_signum: int, _frame: object) -> None:
        threading.Thread(target=server.shutdown, daemon=True).start()

    signal.signal(signal.SIGTERM, _shutdown)
    signal.signal(signal.SIGINT, _shutdown)

    LOG.info(
        "Listening on http://%s:%d (users=%s, session TTL %ds)",
        cfg.listen_host,
        cfg.listen_port,
        ",".join(sorted(state.user_targets)),
        cfg.session_ttl_seconds,
    )
    try:
        server.serve_forever()
    finally:
        server.server_close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
