# Shared MQTT publishing helpers for ext/*2mqtt.sh scripts.
# Callers set BROKER, PORT, MQTT_USER, MQTT_PASS, and DRY_RUN before calling pub().

PUB_FAILURES=0
PUBLISHED_COUNT=0

# Publish a retained QoS-1 MQTT message. Non-fatal on failure so one unreachable
# topic does not abort the rest of a run; call check_pub_failures at exit.
pub() {
  local topic="$1" payload="$2"
  if [[ "${DRY_RUN:-0}" == "1" ]]; then
    printf '%s %s\n' "$topic" "$payload"
    return
  fi
  local args=(-h "$BROKER" -p "$PORT" -q 1 -r -t "$topic" -m "$payload")
  [[ -n "${MQTT_USER:-}" ]] && args+=(-u "$MQTT_USER")
  [[ -n "${MQTT_PASS:-}" ]] && args+=(-P "$MQTT_PASS")
  if ! mosquitto_pub "${args[@]}"; then
    echo "failed to publish ${topic}" >&2
    PUB_FAILURES=$(( PUB_FAILURES + 1 ))
  fi
}

# Publish (empty=0) or clear (empty=1) retained HA discovery configs from a
# Nix-generated JSON array of {topic, payload}. Sets PUBLISHED_COUNT in the
# caller's shell (must NOT be called inside $() so PUB_FAILURES propagates).
publish_from_file() {
  local file="$1" empty="$2" count=0 topic payload
  while IFS=$'\t' read -r topic payload; do
    [[ -n "$topic" ]] || continue
    if [[ "$empty" == "1" ]]; then
      pub "$topic" ""
    else
      pub "$topic" "$payload"
    fi
    count=$(( count + 1 ))
  done < <(jq -r '.[] | "\(.topic)\t\(.payload | tojson)"' "$file")
  PUBLISHED_COUNT="$count"
}

# Turn a newline-separated problem list into a compact JSON array.
problems_json() {
  jq -R -s -c 'split("\n") | map(select(length > 0))' <<<"${1:-}"
}

check_pub_failures() {
  if [[ "$PUB_FAILURES" -gt 0 ]]; then
    echo "${PUB_FAILURES} publish failure(s)" >&2
    exit 1
  fi
}
