#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="${REPO_ROOT}/ext/photoprism-prioritize.sh"

FAILURES=0
TESTS=0

pass() { TESTS=$(( TESTS + 1 )); echo "  PASS: $1"; }
fail() { TESTS=$(( TESTS + 1 )); FAILURES=$(( FAILURES + 1 )); echo "  FAIL: $1" >&2; }

assert_eq() {
  local label="$1" expected="$2" actual="$3"
  if [[ "$expected" == "$actual" ]]; then
    pass "$label"
  else
    fail "$label (expected: ${expected}, actual: ${actual})"
  fi
}

# Source only the function definitions (stop before `while true`)
eval "$(sed '/^while true;/,$d' "$SCRIPT")"

echo "=== test-photoprism-prioritize.sh ==="

# 1. Nginx access log line with glob characters (* and ?) in query string
log_line='10.0.0.5 - - [12/Dec/2026:10:30:45 +0100] "GET /api/v1/photos?q=*&count=10 HTTP/2.0" 200 1234 "-" "Mozilla/5.0"'
expected_ts="$(date -d "2026-12-12 10:30:45" '+%s')"
actual_ts="$(ts "$log_line")"
assert_eq "ts parses nginx access log with globs in URL" "$expected_ts" "$actual_ts"

# 2. Empty/malformed log line returns 0
assert_eq "ts returns 0 on malformed line" "0" "$(ts "not a log line")"

# 3. Journal line with positive UTC offset (different from TZ=UTC to catch stripped offset)
j_pos='Dec 12 10:30:45 nhtpc photoprism[123]: time="2026-12-12T10:30:45+02:00" level=info msg="index: updated main"'
expected_pos="$(TZ=UTC date -d "2026-12-12T10:30:45+02:00" '+%s')"
assert_eq "ts_journal parses +02:00 ISO timestamp accurately" "$expected_pos" "$(TZ=UTC ts_journal "$j_pos")"

# 4. Journal line with Z (UTC)
j_utc='Dec 12 10:30:45 nhtpc photoprism[123]: time="2026-12-12T09:30:45Z" level=info msg="index: added main *test*"'
expected_utc="$(date -d "2026-12-12T09:30:45Z" '+%s')"
assert_eq "ts_journal parses Z ISO timestamp with globs" "$expected_utc" "$(ts_journal "$j_utc")"

# 5. Journal line with negative UTC offset
j_neg='Dec 12 10:30:45 nhtpc photoprism[123]: time="2026-12-12T04:30:45-05:00" level=info msg="index: added main"'
expected_neg="$(date -d "2026-12-12T04:30:45-05:00" '+%s')"
assert_eq "ts_journal parses -05:00 ISO timestamp" "$expected_neg" "$(ts_journal "$j_neg")"

# 6. get_last_journal succeeds under set -e when journalctl exits 1 (no matches)
journalctl() { return 1; }
actual_empty="$(get_last_journal)"
unset -f journalctl
assert_eq "get_last_journal handles empty journalctl (exit 1) under set -e" "" "$actual_empty"

echo "photoprism-prioritize: $(( TESTS - FAILURES ))/${TESTS} passed"
(( FAILURES == 0 ))
