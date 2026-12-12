#!/usr/bin/env bash
#
# network2mqtt — network-path measurements for Home Assistant over MQTT; today a
# few pings a minute to a handful of fixed targets (topic system/network/latency).
# Called by services/network2mqtt.nix; same shape
# as wireguard2mqtt.sh and blocky-stats2mqtt.sh: the host judges itself
# (`problems` is computed here) and entities register through retained MQTT
# discovery generated in Nix.
#
# Modes:
#   probe      ping every target (in parallel), publish one retained record per
#              target plus a summary record on the base topic
#   discovery  publish the retained HA discovery configs
#   purge      delete those discovery configs (empty retained payload)
#
# Deliberately small. This runs every minute, so it keeps no local state (MQTT
# retain is the state store), prints nothing on success, and the only thing it
# forks besides ping is jq and mosquitto_pub.
set -euo pipefail

MODE="${1:-probe}"

TOPIC="${N2M_TOPIC:?N2M_TOPIC is required}"
BROKER="${N2M_BROKER:-localhost}"
PORT="${N2M_PORT:-1883}"
MQTT_USER="${N2M_MQTT_USER:-}"
MQTT_PASS="${N2M_MQTT_PASS:-}"
# name<TAB>host<TAB>alert(0|1), generated in Nix from the module's target list.
TARGETS_FILE="${N2M_TARGETS_FILE:?N2M_TARGETS_FILE is required}"
COUNT="${N2M_COUNT:-10}"
INTERVAL="${N2M_PING_INTERVAL:-0.2}"
# A target counts as a problem (if it is allowed to alert) when this run's loss
# or average RTT crosses these.
LOSS_PROBLEM_PCT="${N2M_LOSS_PROBLEM_PCT:-20}"
RTT_PROBLEM_MS="${N2M_RTT_PROBLEM_MS:-100}"

PUB_FAILURES=0

pub() {
  local topic="$1" payload="$2"
  if [[ "${N2M_DRY_RUN:-0}" == "1" ]]; then
    printf '%s %s\n' "$topic" "$payload"
    return
  fi
  local args=(-h "$BROKER" -p "$PORT" -q 1 -r -t "$topic" -m "$payload")
  [[ -n "$MQTT_USER" ]] && args+=(-u "$MQTT_USER")
  [[ -n "$MQTT_PASS" ]] && args+=(-P "$MQTT_PASS")
  if ! mosquitto_pub "${args[@]}"; then
    echo "failed to publish ${topic}" >&2
    PUB_FAILURES=$(( PUB_FAILURES + 1 ))
  fi
}

PUBLISHED_COUNT=0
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

case "$MODE" in
  discovery)
    file="${N2M_DISCOVERY_FILE:?N2M_DISCOVERY_FILE is required for discovery mode}"
    publish_from_file "$file" 0
    echo "published ${PUBLISHED_COUNT} discovery configs" >&2
    ;;

  purge)
    file="${N2M_DISCOVERY_FILE:?N2M_DISCOVERY_FILE is required for purge mode}"
    publish_from_file "$file" 1
    echo "purged ${PUBLISHED_COUNT} discovery configs" >&2
    echo "now run: systemctl start network2mqtt-discovery" >&2
    ;;

  probe)
    now="$(date +%s)"
    work="$(mktemp -d)"
    trap 'rm -rf "$work"' EXIT

    # All targets at once: the run takes as long as the slowest target, not
    # the sum. ping exits non-zero when nothing came back; that is a result
    # here, not an error, hence the `|| true`.
    while IFS=$'\t' read -r name host _alert || [[ -n "$name" ]]; do
      [[ -n "$name" ]] || continue
      ping -n -q -c "$COUNT" -i "$INTERVAL" -W 1 "$host" >"$work/$name" 2>&1 || true &
    done < "$TARGETS_FILE"
    wait

    problems=""
    targets_total=0
    targets_reachable=0

    while IFS=$'\t' read -r name host alert || [[ -n "$name" ]]; do
      [[ -n "$name" ]] || continue
      targets_total=$(( targets_total + 1 ))
      out="$work/$name"

      # "5 packets transmitted, 5 received, 0% packet loss, time 804ms"
      # "rtt min/avg/max/mdev = 11.765/17.074/22.953/3.987 ms"  (absent on 100% loss)
      sent="$(sed -n 's/^\([0-9]*\) packets transmitted.*/\1/p' "$out")"
      received="$(sed -n 's/.* transmitted, \([0-9]*\) received.*/\1/p' "$out")"
      rtt="$(sed -n 's#^rtt min/avg/max/mdev = \([0-9.]*\)/\([0-9.]*\)/\([0-9.]*\)/\([0-9.]*\) ms.*#\1 \2 \3 \4#p' "$out")"
      sent="${sent:-$COUNT}"
      received="${received:-0}"
      loss=$(( (sent - received) * 100 / (sent > 0 ? sent : 1) ))
      (( loss < 0 )) && loss=0

      reachable=false
      if (( received > 0 )); then
        reachable=true
        targets_reachable=$(( targets_reachable + 1 ))
      fi

      if [[ -n "$rtt" ]]; then
        read -r rtt_min rtt_avg rtt_max jitter <<<"$rtt"
      else
        rtt_min=""; rtt_avg=""; rtt_max=""; jitter=""
      fi

      if [[ "$alert" == "1" ]]; then
        if (( received == 0 )); then
          add="${name} (${host}) unreachable"
        elif (( loss >= LOSS_PROBLEM_PCT )); then
          add="${name} (${host}) ${loss}% packet loss"
        elif [[ -n "$rtt_avg" ]] && (( 10#${rtt_avg%.*} >= RTT_PROBLEM_MS )); then
          add="${name} (${host}) ${rtt_avg} ms average latency"
        else
          add=""
        fi
        [[ -n "$add" ]] && problems+="${add}"$'\n'
      fi

      payload="$(jq -n -c \
        --argjson ts "$now" \
        --arg name "$name" --arg host "$host" \
        --argjson reachable "$reachable" \
        --argjson sent "$sent" --argjson received "$received" --argjson loss "$loss" \
        --arg rtt_min "$rtt_min" --arg rtt "$rtt_avg" --arg rtt_max "$rtt_max" --arg jitter "$jitter" \
        '{ ts: $ts, name: $name, host: $host, reachable: $reachable,
           sent: $sent, received: $received, loss: $loss,
           rtt:     (if $rtt     == "" then null else ($rtt     | tonumber) end),
           rtt_min: (if $rtt_min == "" then null else ($rtt_min | tonumber) end),
           rtt_max: (if $rtt_max == "" then null else ($rtt_max | tonumber) end),
           jitter:  (if $jitter  == "" then null else ($jitter  | tonumber) end) }')"
      pub "${TOPIC}/target/${name}" "$payload"
    done < "$TARGETS_FILE"

    problems_json="$(jq -R -s -c 'split("\n") | map(select(length > 0))' <<<"$problems")"
    payload="$(jq -n -c \
      --argjson ts "$now" \
      --argjson targets_total "$targets_total" \
      --argjson targets_reachable "$targets_reachable" \
      --argjson problems "$problems_json" \
      '{ ts: $ts, targets_total: $targets_total, targets_reachable: $targets_reachable,
         problems: $problems, problem_count: ($problems | length) }')"
    pub "$TOPIC" "$payload"
    ;;

  *)
    echo "unknown mode: $MODE" >&2
    exit 1
    ;;
esac

if [[ "$PUB_FAILURES" -gt 0 ]]; then
  echo "${PUB_FAILURES} publish failure(s)" >&2
  exit 1
fi
