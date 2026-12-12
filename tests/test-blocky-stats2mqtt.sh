#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="${REPO_ROOT}/ext/blocky-stats2mqtt.sh"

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

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

MOCK_BIN="${TMP}/bin"
mkdir -p "$MOCK_BIN"
PUB_LOG="${TMP}/pub.log"

{ printf '#!%s\n' "$BASH"; cat <<'EOF'
if [[ "${MOCK_PUB_FAIL:-0}" == "1" ]]; then
  exit 1
fi
topic=""
msg=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -t) topic="$2"; shift 2 ;;
    -m) msg="$2"; shift 2 ;;
    -h|-p|-q|-u|-P) shift 2 ;;
    -r) shift ;;
    *) shift ;;
  esac
done
if [[ -n "$msg" ]] && compact="$(jq -c . <<<"$msg" 2>/dev/null)"; then
  msg="$compact"
fi
printf '%s\t%s\n' "$topic" "$msg" >> "${MOCK_PUB_LOG}"
EOF
} > "${MOCK_BIN}/mosquitto_pub"
chmod +x "${MOCK_BIN}/mosquitto_pub"

{ printf '#!%s\n' "$BASH"; cat <<'EOF'
cat "${MOCK_METRICS_FILE}"
EOF
} > "${MOCK_BIN}/curl"
chmod +x "${MOCK_BIN}/curl"

echo "=== test-blocky-stats2mqtt.sh ==="

NOW="$(date +%s)"
FRESH_REFRESH=$(( NOW - 3600 ))
STALE_REFRESH=$(( NOW - 200000 ))
STATE="${TMP}/state"
METRICS="${TMP}/metrics.prom"

# 1. First run: scientific notation + cutoff/ad-block split, no prior state -> deltas 0, no alert
cat > "$METRICS" <<EOF
# HELP blocky_response_total Number of total responses
blocky_build_info{build_time="2026-01-01",version="v0.25"} 1
blocky_blocking_enabled 1
blocky_last_list_group_refresh_timestamp_seconds ${FRESH_REFRESH}
blocky_cache_entries 500
blocky_prefetch_domain_name_cache_entries 50
blocky_denylist_cache_entries{group="ads"} 100000
blocky_allowlist_cache_entries{group="ads"} 10
blocky_error_total 2
blocky_failed_downloads_total 3
blocky_response_total{client="pc",reason="CACHED",response_code="NOERROR",response_type="CACHED"} 1.5e+06
blocky_response_total{client="pc",reason="RESOLVED (https://1.1.1.1)",response_code="NOERROR",response_type="RESOLVED"} 500000
blocky_response_total{client="pc",reason="BLOCKED (ads,trackers)",response_code="NXDOMAIN",response_type="BLOCKED"} 100000
blocky_response_total{client="charger",reason="BLOCKED CNAME (everything)",response_code="NXDOMAIN",response_type="BLOCKED"} 900000
EOF

: > "$PUB_LOG"
PATH="${MOCK_BIN}:${PATH}" \
  MOCK_PUB_LOG="$PUB_LOG" \
  MOCK_METRICS_FILE="$METRICS" \
  BS_METRICS_URL="http://localhost:4000/metrics" \
  BS_TOPIC="system/network/blocky" \
  BS_STATE="$STATE" \
  bash "$SCRIPT" stats >/dev/null

r1="$(awk -F'\t' '$1=="system/network/blocky"{print $2}' "$PUB_LOG")"
assert_eq "run1 version" "v0.25" "$(jq -r '.version' <<<"$r1")"
assert_eq "run1 queries_total (scientific notation)" "3000000" "$(jq -r '.queries_total' <<<"$r1")"
assert_eq "run1 cached_total" "1500000" "$(jq -r '.cached_total' <<<"$r1")"
assert_eq "run1 blocked_total (ads only)" "100000" "$(jq -r '.blocked_total' <<<"$r1")"
assert_eq "run1 cutoff_total" "900000" "$(jq -r '.devices_without_internet_blocked_total' <<<"$r1")"
assert_eq "run1 resolved_total" "500000" "$(jq -r '.resolved_total' <<<"$r1")"
assert_eq "run1 deltas are 0 on first run" "0" "$(jq -r '.queries' <<<"$r1")"
assert_eq "run1 no spurious failed_downloads alert" "0" "$(jq -r '.problem_count' <<<"$r1")"

# 2. Second run: +60 cached, +20 ad-blocked, +20 resolved, +900 cutoff, +1 failed download
# Filterable = 60 + 20 + 20 = 100 -> blocked_pct = 20.0, cache_hit_pct = 60.0, queries = 1000
cat > "$METRICS" <<EOF
blocky_build_info{version="v0.25"} 1
blocky_blocking_enabled 1
blocky_last_list_group_refresh_timestamp_seconds ${FRESH_REFRESH}
blocky_cache_entries 510
blocky_prefetch_domain_name_cache_entries 50
blocky_denylist_cache_entries{group="ads"} 100000
blocky_allowlist_cache_entries{group="ads"} 10
blocky_error_total 2
blocky_failed_downloads_total 4
blocky_response_total{client="pc",reason="CACHED",response_code="NOERROR",response_type="CACHED"} 1500060
blocky_response_total{client="pc",reason="RESOLVED (https://1.1.1.1)",response_code="NOERROR",response_type="RESOLVED"} 500020
blocky_response_total{client="pc",reason="BLOCKED (ads)",response_code="NXDOMAIN",response_type="BLOCKED"} 100020
blocky_response_total{client="charger",reason="BLOCKED (everything)",response_code="NXDOMAIN",response_type="BLOCKED"} 900900
EOF

: > "$PUB_LOG"
PATH="${MOCK_BIN}:${PATH}" \
  MOCK_PUB_LOG="$PUB_LOG" \
  MOCK_METRICS_FILE="$METRICS" \
  BS_METRICS_URL="http://localhost:4000/metrics" \
  BS_TOPIC="system/network/blocky" \
  BS_STATE="$STATE" \
  bash "$SCRIPT" stats >/dev/null

r2="$(awk -F'\t' '$1=="system/network/blocky"{print $2}' "$PUB_LOG")"
assert_eq "run2 queries delta includes cutoff" "1000" "$(jq -r '.queries' <<<"$r2")"
assert_eq "run2 blocked delta excludes cutoff" "20" "$(jq -r '.blocked' <<<"$r2")"
assert_eq "run2 cutoff delta" "900" "$(jq -r '.devices_without_internet_blocked' <<<"$r2")"
assert_eq "run2 blocked_pct excludes cutoff" "20.0" "$(jq -r '.blocked_pct' <<<"$r2")"
assert_eq "run2 cache_hit_pct excludes cutoff" "60.0" "$(jq -r '.cache_hit_pct' <<<"$r2")"
assert_eq "run2 failed_downloads delta alerts" "1" "$(jq -r '.problem_count' <<<"$r2")"

# 3. Publish failure must NOT overwrite state and must exit non-zero
state_before="$(cat "$STATE")"
cat > "$METRICS" <<EOF
blocky_build_info{version="v0.25"} 1
blocky_blocking_enabled 0
blocky_last_list_group_refresh_timestamp_seconds ${STALE_REFRESH}
blocky_response_total{client="pc",reason="CACHED",response_code="NOERROR",response_type="CACHED"} 1600000
EOF

if PATH="${MOCK_BIN}:${PATH}" \
  MOCK_PUB_LOG="$PUB_LOG" \
  MOCK_PUB_FAIL=1 \
  MOCK_METRICS_FILE="$METRICS" \
  BS_METRICS_URL="http://localhost:4000/metrics" \
  BS_TOPIC="system/network/blocky" \
  BS_STATE="$STATE" \
  bash "$SCRIPT" stats >/dev/null 2>&1; then
  fail "stats should exit non-zero on publish failure"
else
  pass "stats exits non-zero on publish failure"
fi

state_after="$(cat "$STATE")"
assert_eq "state file preserved on publish failure" "$state_before" "$state_after"

# 4. Discovery preserves escaped quotes and exits non-zero on failure
DISCOVERY="${TMP}/discovery.json"
cat > "$DISCOVERY" <<'EOF'
[{"topic":"homeassistant/sensor/blocky/config","payload":{"value_template":"{{ \"ok\" }}"}}]
EOF

: > "$PUB_LOG"
PATH="${MOCK_BIN}:${PATH}" \
  MOCK_PUB_LOG="$PUB_LOG" \
  BS_METRICS_URL="http://localhost:4000/metrics" \
  BS_TOPIC="system/network/blocky" \
  BS_DISCOVERY_FILE="$DISCOVERY" \
  bash "$SCRIPT" discovery 2>/dev/null

disc_payload="$(awk -F'\t' '$1=="homeassistant/sensor/blocky/config"{print $2}' "$PUB_LOG")"
if jq -e '.value_template == "{{ \"ok\" }}"' <<<"$disc_payload" >/dev/null 2>&1; then
  pass "discovery JSON with escaped quotes is valid"
else
  fail "discovery JSON with escaped quotes corrupted: ${disc_payload}"
fi

if PATH="${MOCK_BIN}:${PATH}" \
  MOCK_PUB_LOG="$PUB_LOG" \
  MOCK_PUB_FAIL=1 \
  BS_METRICS_URL="http://localhost:4000/metrics" \
  BS_TOPIC="system/network/blocky" \
  BS_DISCOVERY_FILE="$DISCOVERY" \
  bash "$SCRIPT" discovery >/dev/null 2>&1; then
  fail "discovery should exit non-zero on publish failure"
else
  pass "discovery exits non-zero on publish failure"
fi

echo "blocky-stats2mqtt: $(( TESTS - FAILURES ))/${TESTS} passed"
(( FAILURES == 0 ))
