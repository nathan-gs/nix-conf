#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="${REPO_ROOT}/ext/network2mqtt.sh"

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
printf '%s\t%s\n' "$topic" "$msg" >> "${MOCK_PUB_LOG}"
EOF
} > "${MOCK_BIN}/mosquitto_pub"
chmod +x "${MOCK_BIN}/mosquitto_pub"

{ printf '#!%s\n' "$BASH"; cat <<'EOF'
host="${!#}"
case "$host" in
  1.1.1.1)
    cat <<'OUT'
PING 1.1.1.1 (1.1.1.1) 56(84) bytes of data.

--- 1.1.1.1 ping statistics ---
10 packets transmitted, 10 received, 0% packet loss, time 1805ms
rtt min/avg/max/mdev = 10.100/12.345/15.200/1.500 ms
OUT
    exit 0
    ;;
  8.8.8.8)
    cat <<'OUT'
PING 8.8.8.8 (8.8.8.8) 56(84) bytes of data.

--- 8.8.8.8 ping statistics ---
10 packets transmitted, 7 received, 30% packet loss, time 1805ms
rtt min/avg/max/mdev = 20.000/25.500/30.000/3.000 ms
OUT
    exit 0
    ;;
  9.9.9.9)
    cat <<'OUT'
PING 9.9.9.9 (9.9.9.9) 56(84) bytes of data.

--- 9.9.9.9 ping statistics ---
10 packets transmitted, 10 received, 0% packet loss, time 1805ms
rtt min/avg/max/mdev = 95.000/125.400/150.000/10.000 ms
OUT
    exit 0
    ;;
  192.0.2.1)
    cat <<'OUT'
PING 192.0.2.1 (192.0.2.1) 56(84) bytes of data.

--- 192.0.2.1 ping statistics ---
10 packets transmitted, 0 received, 100% packet loss, time 2000ms
OUT
    exit 1
    ;;
  198.51.100.1)
    # Duplicate packets: received > sent
    cat <<'OUT'
PING 198.51.100.1 (198.51.100.1) 56(84) bytes of data.

--- 198.51.100.1 ping statistics ---
10 packets transmitted, 11 received, +1 duplicates, 0% packet loss, time 1805ms
rtt min/avg/max/mdev = 5.000/6.000/7.000/0.500 ms
OUT
    exit 0
    ;;
esac
EOF
} > "${MOCK_BIN}/ping"
chmod +x "${MOCK_BIN}/ping"

echo "=== test-network2mqtt.sh ==="

# 1. Probe mode with healthy, lossy, high-rtt, unreachable (alert=0), and dup-packet targets (no trailing newline)
TARGETS="${TMP}/targets.tsv"
printf 'cf\t1.1.1.1\t1\ngoogle\t8.8.8.8\t1\nquad9\t9.9.9.9\t1\nisp\t192.0.2.1\t0\ndup\t198.51.100.1\t1' > "$TARGETS"

: > "$PUB_LOG"
PATH="${MOCK_BIN}:${PATH}" \
  MOCK_PUB_LOG="$PUB_LOG" \
  N2M_TOPIC="system/network/latency" \
  N2M_TARGETS_FILE="$TARGETS" \
  bash "$SCRIPT" probe

cf_json="$(awk -F'\t' '$1=="system/network/latency/target/cf"{print $2}' "$PUB_LOG")"
google_json="$(awk -F'\t' '$1=="system/network/latency/target/google"{print $2}' "$PUB_LOG")"
isp_json="$(awk -F'\t' '$1=="system/network/latency/target/isp"{print $2}' "$PUB_LOG")"
dup_json="$(awk -F'\t' '$1=="system/network/latency/target/dup"{print $2}' "$PUB_LOG")"
summary_json="$(awk -F'\t' '$1=="system/network/latency"{print $2}' "$PUB_LOG")"

assert_eq "cf reachable" "true" "$(jq -r '.reachable' <<<"$cf_json")"
assert_eq "cf rtt" "12.345" "$(jq -r '.rtt' <<<"$cf_json")"
assert_eq "cf loss" "0" "$(jq -r '.loss' <<<"$cf_json")"
assert_eq "google loss" "30" "$(jq -r '.loss' <<<"$google_json")"
assert_eq "isp reachable false" "false" "$(jq -r '.reachable' <<<"$isp_json")"
assert_eq "isp rtt null" "null" "$(jq -r '.rtt' <<<"$isp_json")"
assert_eq "isp loss 100" "100" "$(jq -r '.loss' <<<"$isp_json")"
assert_eq "dup target parsed without trailing newline" "true" "$(jq -r '.reachable' <<<"$dup_json")"
assert_eq "dup loss clamped to 0" "0" "$(jq -r '.loss' <<<"$dup_json")"
assert_eq "summary targets_total" "5" "$(jq -r '.targets_total' <<<"$summary_json")"
assert_eq "summary targets_reachable" "4" "$(jq -r '.targets_reachable' <<<"$summary_json")"
assert_eq "summary problem_count (google loss + quad9 rtt, isp alert=0 excluded)" "2" "$(jq -r '.problem_count' <<<"$summary_json")"

# 2. Discovery mode preserves valid JSON with escaped quotes
DISCOVERY="${TMP}/discovery.json"
cat > "$DISCOVERY" <<'EOF'
[
  {
    "topic": "homeassistant/sensor/test/config",
    "payload": {
      "name": "Test \"Quoted\"",
      "value_template": "{{ \"ok\" if value_json.reachable else \"down\" }}"
    }
  }
]
EOF

: > "$PUB_LOG"
PATH="${MOCK_BIN}:${PATH}" \
  MOCK_PUB_LOG="$PUB_LOG" \
  N2M_TOPIC="system/network/latency" \
  N2M_TARGETS_FILE="$TARGETS" \
  N2M_DISCOVERY_FILE="$DISCOVERY" \
  bash "$SCRIPT" discovery 2>/dev/null

disc_payload="$(awk -F'\t' '$1=="homeassistant/sensor/test/config"{print $2}' "$PUB_LOG")"
if jq -e '.name == "Test \"Quoted\""' <<<"$disc_payload" >/dev/null 2>&1; then
  pass "discovery JSON with escaped quotes is valid"
else
  fail "discovery JSON with escaped quotes corrupted: ${disc_payload}"
fi

# 3. Discovery mode exits non-zero when mosquitto_pub fails
if PATH="${MOCK_BIN}:${PATH}" \
  MOCK_PUB_LOG="$PUB_LOG" \
  MOCK_PUB_FAIL=1 \
  N2M_TOPIC="system/network/latency" \
  N2M_TARGETS_FILE="$TARGETS" \
  N2M_DISCOVERY_FILE="$DISCOVERY" \
  bash "$SCRIPT" discovery >/dev/null 2>&1; then
  fail "discovery should exit non-zero on publish failure"
else
  pass "discovery exits non-zero on publish failure"
fi

# 4. Dry-run discovery writes to stdout cleanly
dry_out="$(PATH="${MOCK_BIN}:${PATH}" \
  N2M_DRY_RUN=1 \
  N2M_TOPIC="system/network/latency" \
  N2M_TARGETS_FILE="$TARGETS" \
  N2M_DISCOVERY_FILE="$DISCOVERY" \
  bash "$SCRIPT" discovery 2>/dev/null)"
if [[ "$dry_out" == homeassistant/sensor/test/config\ * ]]; then
  pass "dry-run discovery writes payload to stdout"
else
  fail "dry-run discovery stdout was empty or malformed: ${dry_out}"
fi

echo "network2mqtt: $(( TESTS - FAILURES ))/${TESTS} passed"
(( FAILURES == 0 ))
