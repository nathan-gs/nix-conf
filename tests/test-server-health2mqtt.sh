#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="${REPO_ROOT}/ext/server-health2mqtt.sh"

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
if [[ -n "${MOCK_SUB_OUTPUT:-}" ]]; then
  printf '%s\n' "${MOCK_SUB_OUTPUT}"
  exit 0
fi
exit 1
EOF
} > "${MOCK_BIN}/mosquitto_sub"
chmod +x "${MOCK_BIN}/mosquitto_sub"

{ printf '#!%s\n' "$BASH"; cat <<'EOF'
dev="${!#}"
case "$dev" in
  *SLEEPING1)
    cat <<'JSON'
{"smartctl":{"exit_status":2},"power_mode":{"name":"STANDBY"}}
JSON
    exit 2
    ;;
  *HEALTHY1)
    cat <<'JSON'
{
  "smartctl":{"exit_status":0},
  "model_name":"ST4000",
  "serial_number":"HEALTHY1",
  "device":{"protocol":"ATA"},
  "smart_status":{"passed":true},
  "temperature":{"current":34},
  "power_on_time":{"hours":12000},
  "ata_smart_attributes":{
    "table":[
      {"name":"Reallocated_Sector_Ct","raw":{"value":8}},
      {"name":"Current_Pending_Sector","raw":{"value":0}}
    ]
  }
}
JSON
    exit 0
    ;;
  *FAILING1)
    cat <<'JSON'
{
  "smartctl":{"exit_status":0},
  "model_name":"NVME1",
  "serial_number":"FAILING1",
  "device":{"protocol":"NVMe"},
  "smart_status":{"passed":false},
  "nvme_smart_health_information_log":{
    "temperature":55,
    "power_on_hours":500,
    "percentage_used":90,
    "media_errors":2,
    "critical_warning":1
  }
}
JSON
    exit 0
    ;;
esac
EOF
} > "${MOCK_BIN}/smartctl"
chmod +x "${MOCK_BIN}/smartctl"

{ printf '#!%s\n' "$BASH"; cat <<'EOF'
path="${!#}"
case "$path" in
  /media/data|/media/media) exit 0 ;;
  *) exit 1 ;;
esac
EOF
} > "${MOCK_BIN}/mountpoint"
chmod +x "${MOCK_BIN}/mountpoint"

{ printf '#!%s\n' "$BASH"; cat <<'EOF'
case "$1 $2" in
  "device stats")
    cat <<'OUT'
[/dev/sda1].write_io_errs    5
[/dev/sda1].read_io_errs     0
[/dev/sda1].flush_io_errs    0
[/dev/sda1].corruption_errs  0
[/dev/sda1].generation_errs  0
OUT
    ;;
  "filesystem usage")
    cat <<'OUT'
Overall:
    Device size:                  1000000000
    Device allocated:              500000000
    Device unallocated:            500000000
    Device missing:                        0
    Used:                          400000000
    Free (estimated):              600000000
OUT
    ;;
  "scrub status")
    cat <<'OUT'
UUID:             00000000-0000-0000-0000-000000000000
Scrub started:    Mon Dec 10 00:00:00 2026
Status:           finished
Duration:         1:00:00
Error summary:    no errors found
OUT
    ;;
esac
EOF
} > "${MOCK_BIN}/btrfs"
chmod +x "${MOCK_BIN}/btrfs"

{ printf '#!%s\n' "$BASH"; cat <<'EOF'
exit 0
EOF
} > "${MOCK_BIN}/sleep"
chmod +x "${MOCK_BIN}/sleep"

{ printf '#!%s\n' "$BASH"; cat <<'EOF'
exit 0
EOF
} > "${MOCK_BIN}/systemctl"
chmod +x "${MOCK_BIN}/systemctl"

echo "=== test-server-health2mqtt.sh ==="

DISK_METRICS="${TMP}/disk-metrics.json"
cat > "$DISK_METRICS" <<'EOF'
[
  {"label":"healthy1","key":"temperature_c","topic":"homeassistant/sensor/healthy1_temp/config","payload":{"value_template":"{{ \"temp\" }}"}},
  {"label":"healthy1","key":"wear_pct","topic":"homeassistant/sensor/healthy1_wear/config","payload":{"name":"Wear"}},
  {"label":"failing1","key":"smart_ok","topic":"homeassistant/binary_sensor/failing1_ok/config","payload":{"name":"SMART OK"}}
]
EOF

# 1. Disks mode: healthy disk at baseline, sleeping disk with existing retained data, failing NVMe, and btrfs at baseline
: > "$PUB_LOG"
PATH="${MOCK_BIN}:${PATH}" \
  MOCK_PUB_LOG="$PUB_LOG" \
  MOCK_SUB_OUTPUT='{"ts":123}' \
  SH_HOST="nhtpc" \
  SH_TOPIC_PREFIX="system/network/server/nhtpc" \
  SH_ROOT_DISK="/dev/disk/by-id/nvme-TEST_FAILING1" \
  SH_DATA_DISKS="/dev/disk/by-id/ata-TEST_HEALTHY1 /dev/disk/by-id/ata-TEST_SLEEPING1" \
  SH_BTRFS_MOUNT="/media/data" \
  SH_BTRFS_VOLUMES="data media" \
  SH_BASELINE_REALLOCATED="healthy1=8" \
  SH_BASELINE_BTRFS_ERRORS="5" \
  SH_DISK_METRICS_FILE="$DISK_METRICS" \
  bash "$SCRIPT" disks

healthy_json="$(awk -F'\t' '$1=="system/network/server/nhtpc/disk/healthy1"{print $2}' "$PUB_LOG")"
failing_json="$(awk -F'\t' '$1=="system/network/server/nhtpc/disk/failing1"{print $2}' "$PUB_LOG")"
sleep_standby="$(awk -F'\t' '$1=="system/network/server/nhtpc/disk/sleeping1/standby"{print $2}' "$PUB_LOG")"
sleep_data="$(awk -F'\t' '$1=="system/network/server/nhtpc/disk/sleeping1"{print $2}' "$PUB_LOG")"
btrfs_json="$(awk -F'\t' '$1=="system/network/server/nhtpc/btrfs"{print $2}' "$PUB_LOG")"

assert_eq "healthy disk at reallocated baseline has 0 problems" "0" "$(jq -r '.problem_count' <<<"$healthy_json")"
assert_eq "healthy disk temperature parsed" "34" "$(jq -r '.temperature_c' <<<"$healthy_json")"
assert_eq "sleeping disk publishes standby ON" "ON" "$sleep_standby"
assert_eq "sleeping disk with retained data does not overwrite data topic" "" "$sleep_data"
assert_eq "failing NVMe raises multiple problems (smart_ok+media_errors+crit+temp+wear)" "5" "$(jq -r '.problem_count' <<<"$failing_json")"
assert_eq "btrfs at error baseline has 0 problems" "0" "$(jq -r '.problem_count' <<<"$btrfs_json")"

# Verify publish_disk_metrics preserved escaped quotes, cleared null wear_pct, and did NOT clear boolean false smart_ok
temp_disc="$(awk -F'\t' '$1=="homeassistant/sensor/healthy1_temp/config"{print $2}' "$PUB_LOG")"
wear_disc="$(awk -F'\t' '$1=="homeassistant/sensor/healthy1_wear/config"{print $2}' "$PUB_LOG")"
ok_disc="$(awk -F'\t' '$1=="homeassistant/binary_sensor/failing1_ok/config"{print $2}' "$PUB_LOG")"

if jq -e '.value_template == "{{ \"temp\" }}"' <<<"$temp_disc" >/dev/null 2>&1; then
  pass "disk metrics discovery JSON with escaped quotes is valid"
else
  fail "disk metrics discovery JSON corrupted: ${temp_disc}"
fi
assert_eq "null metric wear_pct clears discovery topic" "" "$wear_disc"
if jq -e '.name == "SMART OK"' <<<"$ok_disc" >/dev/null 2>&1; then
  pass "boolean false metric smart_ok is NOT treated as null"
else
  fail "boolean false metric smart_ok was cleared as null: '${ok_disc}'"
fi

# 2. Purge mode only purges THIS host's topics
: > "$PUB_LOG"
PATH="${MOCK_BIN}:${PATH}" \
  MOCK_PUB_LOG="$PUB_LOG" \
  MOCK_SUB_OUTPUT=$'homeassistant/sensor/system_network_server_nhtpc_cpu/config\nhomeassistant/sensor/system_network_server_nnas_cpu/config\nhomeassistant/sensor/other_device/config' \
  SH_HOST="nhtpc" \
  SH_TOPIC_PREFIX="system/network/server/nhtpc" \
  bash "$SCRIPT" purge 2>/dev/null

purged_nhtpc="$(grep -c '^homeassistant/sensor/system_network_server_nhtpc_cpu/config	$' "$PUB_LOG" || true)"
purged_nnas="$(grep -c 'nnas' "$PUB_LOG" || true)"
purged_other="$(grep -c 'other_device' "$PUB_LOG" || true)"
assert_eq "purge removes own host topic" "1" "$purged_nhtpc"
assert_eq "purge does not touch other host" "0" "$purged_nnas"
assert_eq "purge does not touch unrelated integration" "0" "$purged_other"

# 3. Discovery mode preserves escaped quotes
DISCOVERY="${TMP}/discovery.json"
cat > "$DISCOVERY" <<'EOF'
[{"topic":"homeassistant/sensor/sh_test/config","payload":{"value_template":"{{ \"ok\" }}"}}]
EOF

: > "$PUB_LOG"
PATH="${MOCK_BIN}:${PATH}" \
  MOCK_PUB_LOG="$PUB_LOG" \
  SH_HOST="nhtpc" \
  SH_TOPIC_PREFIX="system/network/server/nhtpc" \
  SH_DISCOVERY_FILE="$DISCOVERY" \
  bash "$SCRIPT" discovery 2>/dev/null

sh_disc="$(awk -F'\t' '$1=="homeassistant/sensor/sh_test/config"{print $2}' "$PUB_LOG")"
if jq -e '.value_template == "{{ \"ok\" }}"' <<<"$sh_disc" >/dev/null 2>&1; then
  pass "discovery JSON with escaped quotes is valid"
else
  fail "discovery JSON corrupted: ${sh_disc}"
fi

# 4. Host mode: reboot_required detection and non-problem behavior
run_host_case() {
  local sysdir="$1"
  : > "$PUB_LOG"
  PATH="${MOCK_BIN}:${PATH}" \
    MOCK_PUB_LOG="$PUB_LOG" \
    SH_HOST="nhtpc" \
    SH_TOPIC_PREFIX="system/network/server/nhtpc" \
    SH_SYSTEM_DIR="$sysdir" \
    SH_CPU_TEMP_WARN_C="999" \
    SH_FS_WARN_PCT="101" \
    bash "$SCRIPT" host 2>/dev/null
  awk -F'\t' '$1=="system/network/server/nhtpc/host"{print $2}' "$PUB_LOG"
}

STORE="${TMP}/store"
mkdir -p \
  "${STORE}/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-linux-6.18.66" \
  "${STORE}/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-linux-6.18.67" \
  "${STORE}/cccccccccccccccccccccccccccccccc-linux-6.18.67" \
  "${STORE}/dddddddddddddddddddddddddddddddd-linux-6.18.66-modules" \
  "${STORE}/eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee-linux-6.18.67-modules" \
  "${STORE}/ffffffffffffffffffffffffffffffff-initrd-1" \
  "${STORE}/11111111111111111111111111111111-initrd-2"
touch \
  "${STORE}/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-linux-6.18.66/bzImage" \
  "${STORE}/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-linux-6.18.67/bzImage" \
  "${STORE}/cccccccccccccccccccccccccccccccc-linux-6.18.67/bzImage" \
  "${STORE}/ffffffffffffffffffffffffffffffff-initrd-1/initrd" \
  "${STORE}/11111111111111111111111111111111-initrd-2/initrd"

SYS_SAME="${TMP}/sys-same"
mkdir -p "${SYS_SAME}/booted-system" "${SYS_SAME}/current-system"
ln -s "${STORE}/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-linux-6.18.66/bzImage" "${SYS_SAME}/booted-system/kernel"
ln -s "${STORE}/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-linux-6.18.66/bzImage" "${SYS_SAME}/current-system/kernel"
ln -s "${STORE}/dddddddddddddddddddddddddddddddd-linux-6.18.66-modules" "${SYS_SAME}/booted-system/kernel-modules"
ln -s "${STORE}/dddddddddddddddddddddddddddddddd-linux-6.18.66-modules" "${SYS_SAME}/current-system/kernel-modules"
ln -s "${STORE}/ffffffffffffffffffffffffffffffff-initrd-1/initrd" "${SYS_SAME}/booted-system/initrd"
ln -s "${STORE}/11111111111111111111111111111111-initrd-2/initrd" "${SYS_SAME}/current-system/initrd"

host_initrd_only="$(run_host_case "$SYS_SAME")"
assert_eq "initrd-only change does not require reboot" "false" "$(jq -r '.reboot_required' <<<"$host_initrd_only")"
assert_eq "initrd-only change has null reboot_reason" "null" "$(jq -r '.reboot_reason' <<<"$host_initrd_only")"
assert_eq "initrd-only change reports booted_kernel" "6.18.66" "$(jq -r '.booted_kernel' <<<"$host_initrd_only")"
assert_eq "initrd-only change has 0 problems" "0" "$(jq -r '.problem_count' <<<"$host_initrd_only")"

SYS_KVER="${TMP}/sys-kver"
mkdir -p "${SYS_KVER}/booted-system" "${SYS_KVER}/current-system"
ln -s "${STORE}/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-linux-6.18.66/bzImage" "${SYS_KVER}/booted-system/kernel"
ln -s "${STORE}/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-linux-6.18.67/bzImage" "${SYS_KVER}/current-system/kernel"
ln -s "${STORE}/dddddddddddddddddddddddddddddddd-linux-6.18.66-modules" "${SYS_KVER}/booted-system/kernel-modules"
ln -s "${STORE}/eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee-linux-6.18.67-modules" "${SYS_KVER}/current-system/kernel-modules"

host_kver="$(run_host_case "$SYS_KVER")"
assert_eq "kernel version bump sets reboot_required" "true" "$(jq -r '.reboot_required' <<<"$host_kver")"
assert_eq "kernel version bump sets reboot_reason with versions" "kernel 6.18.66 → 6.18.67" "$(jq -r '.reboot_reason' <<<"$host_kver")"
assert_eq "kernel version bump reports booted_kernel" "6.18.66" "$(jq -r '.booted_kernel' <<<"$host_kver")"
assert_eq "kernel version bump reports current_kernel" "6.18.67" "$(jq -r '.current_kernel' <<<"$host_kver")"
assert_eq "kernel version bump does NOT raise a problem" "0" "$(jq -r '.problem_count' <<<"$host_kver")"

SYS_KREBUILD="${TMP}/sys-krebuild"
mkdir -p "${SYS_KREBUILD}/booted-system" "${SYS_KREBUILD}/current-system"
ln -s "${STORE}/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-linux-6.18.67/bzImage" "${SYS_KREBUILD}/booted-system/kernel"
ln -s "${STORE}/cccccccccccccccccccccccccccccccc-linux-6.18.67/bzImage" "${SYS_KREBUILD}/current-system/kernel"

host_krebuild="$(run_host_case "$SYS_KREBUILD")"
assert_eq "same-version kernel rebuild sets reboot_required" "true" "$(jq -r '.reboot_required' <<<"$host_krebuild")"
assert_eq "same-version kernel rebuild sets rebuilt reason" "kernel rebuilt (6.18.67)" "$(jq -r '.reboot_reason' <<<"$host_krebuild")"
assert_eq "same-version kernel rebuild does NOT raise a problem" "0" "$(jq -r '.problem_count' <<<"$host_krebuild")"

SYS_KMOD="${TMP}/sys-kmod"
mkdir -p "${SYS_KMOD}/booted-system" "${SYS_KMOD}/current-system"
ln -s "${STORE}/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-linux-6.18.66/bzImage" "${SYS_KMOD}/booted-system/kernel"
ln -s "${STORE}/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-linux-6.18.66/bzImage" "${SYS_KMOD}/current-system/kernel"
ln -s "${STORE}/dddddddddddddddddddddddddddddddd-linux-6.18.66-modules" "${SYS_KMOD}/booted-system/kernel-modules"
ln -s "${STORE}/eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee-linux-6.18.67-modules" "${SYS_KMOD}/current-system/kernel-modules"

host_kmod="$(run_host_case "$SYS_KMOD")"
assert_eq "kernel-modules-only change sets reboot_required" "true" "$(jq -r '.reboot_required' <<<"$host_kmod")"
assert_eq "kernel-modules-only change sets modules reason" "kernel modules changed" "$(jq -r '.reboot_reason' <<<"$host_kmod")"
assert_eq "kernel-modules-only change does NOT raise a problem" "0" "$(jq -r '.problem_count' <<<"$host_kmod")"

echo "server-health2mqtt: $(( TESTS - FAILURES ))/${TESTS} passed"
(( FAILURES == 0 ))
