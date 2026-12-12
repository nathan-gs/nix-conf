#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="${REPO_ROOT}/ext/wireguard2mqtt.sh"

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
if [[ "${MOCK_WG_DOWN:-0}" == "1" ]]; then
  exit 1
fi
cat "${MOCK_WG_DUMP}"
EOF
} > "${MOCK_BIN}/wg"
chmod +x "${MOCK_BIN}/wg"

echo "=== test-wireguard2mqtt.sh ==="

NOW="$(date +%s)"
RECENT=$(( NOW - 60 ))
STALE=$(( NOW - 3600 ))

PEERS="${TMP}/peers.tsv"
# Intentionally no trailing newline on last peer
printf 'PUB_NNAS\tnnas\t1\nPUB_STALE\tstale_srv\t1\nPUB_NEVER\tnever_srv\t1\nPUB_PHONE\tphone\t0' > "$PEERS"

DUMP="${TMP}/wg.dump"
cat > "$DUMP" <<EOF
SUPER_SECRET_PRIVATE_KEY	IFACE_PUB_KEY	51820	off
PUB_NNAS	(none)	198.51.100.2:51820	10.100.0.2/32	${RECENT}	1000	2000	25
PUB_STALE	(none)	198.51.100.3:51820	10.100.0.3/32	${STALE}	500	600	off
PUB_NEVER	(none)	(none)	10.100.0.4/32	0	0	0	off
PUB_PHONE	(none)	(none)	10.100.0.5/32	0	10	20	off
EOF

# 1. Normal state run
: > "$PUB_LOG"
PATH="${MOCK_BIN}:${PATH}" \
  MOCK_PUB_LOG="$PUB_LOG" \
  MOCK_WG_DUMP="$DUMP" \
  WG_IFACE="wg0" \
  WG_TOPIC="system/network/wireguard" \
  WG_PEERS_FILE="$PEERS" \
  bash "$SCRIPT" state

if grep -q "SUPER_SECRET_PRIVATE_KEY" "$PUB_LOG" || grep -q "PUB_NNAS" "$PUB_LOG"; then
  fail "key material leaked into published MQTT payloads"
else
  pass "no key material leaked into MQTT payloads"
fi

nnas_json="$(awk -F'\t' '$1=="system/network/wireguard/peer/nnas"{print $2}' "$PUB_LOG")"
phone_json="$(awk -F'\t' '$1=="system/network/wireguard/peer/phone"{print $2}' "$PUB_LOG")"
iface_json="$(awk -F'\t' '$1=="system/network/wireguard"{print $2}' "$PUB_LOG")"

assert_eq "nnas online" "true" "$(jq -r '.online' <<<"$nnas_json")"
assert_eq "nnas rx_bytes" "1000" "$(jq -r '.rx_bytes' <<<"$nnas_json")"
assert_eq "phone parsed without trailing newline" "false" "$(jq -r '.online' <<<"$phone_json")"
assert_eq "phone endpoint null when (none)" "null" "$(jq -r '.endpoint' <<<"$phone_json")"
assert_eq "iface up" "true" "$(jq -r '.up' <<<"$iface_json")"
assert_eq "iface listen_port" "51820" "$(jq -r '.listen_port' <<<"$iface_json")"
assert_eq "iface peers_total" "4" "$(jq -r '.peers_total' <<<"$iface_json")"
assert_eq "iface peers_online" "1" "$(jq -r '.peers_online' <<<"$iface_json")"
assert_eq "iface problem_count (stale_srv + never_srv, not phone)" "2" "$(jq -r '.problem_count' <<<"$iface_json")"

# 2. Interface down
: > "$PUB_LOG"
PATH="${MOCK_BIN}:${PATH}" \
  MOCK_PUB_LOG="$PUB_LOG" \
  MOCK_WG_DOWN=1 \
  WG_IFACE="wg0" \
  WG_TOPIC="system/network/wireguard" \
  WG_PEERS_FILE="$PEERS" \
  bash "$SCRIPT" state 2>/dev/null

down_json="$(awk -F'\t' '$1=="system/network/wireguard"{print $2}' "$PUB_LOG")"
peer_lines="$(grep -c '^system/network/wireguard/peer/' "$PUB_LOG" || true)"
assert_eq "down iface up=false" "false" "$(jq -r '.up' <<<"$down_json")"
assert_eq "down iface problem_count=1" "1" "$(jq -r '.problem_count' <<<"$down_json")"
assert_eq "down iface does not overwrite peer topics" "0" "$peer_lines"

# 3. Discovery preserves escaped quotes and exits non-zero on failure
DISCOVERY="${TMP}/discovery.json"
cat > "$DISCOVERY" <<'EOF'
[{"topic":"homeassistant/sensor/wg/config","payload":{"value_template":"{{ \"up\" }}"}}]
EOF

: > "$PUB_LOG"
PATH="${MOCK_BIN}:${PATH}" \
  MOCK_PUB_LOG="$PUB_LOG" \
  WG_IFACE="wg0" \
  WG_TOPIC="system/network/wireguard" \
  WG_PEERS_FILE="$PEERS" \
  WG_DISCOVERY_FILE="$DISCOVERY" \
  bash "$SCRIPT" discovery 2>/dev/null

disc_payload="$(awk -F'\t' '$1=="homeassistant/sensor/wg/config"{print $2}' "$PUB_LOG")"
if jq -e '.value_template == "{{ \"up\" }}"' <<<"$disc_payload" >/dev/null 2>&1; then
  pass "discovery JSON with escaped quotes is valid"
else
  fail "discovery JSON with escaped quotes corrupted: ${disc_payload}"
fi

if PATH="${MOCK_BIN}:${PATH}" \
  MOCK_PUB_LOG="$PUB_LOG" \
  MOCK_PUB_FAIL=1 \
  WG_IFACE="wg0" \
  WG_TOPIC="system/network/wireguard" \
  WG_PEERS_FILE="$PEERS" \
  WG_DISCOVERY_FILE="$DISCOVERY" \
  bash "$SCRIPT" discovery >/dev/null 2>&1; then
  fail "discovery should exit non-zero on publish failure"
else
  pass "discovery exits non-zero on publish failure"
fi

echo "wireguard2mqtt: $(( TESTS - FAILURES ))/${TESTS} passed"
(( FAILURES == 0 ))
