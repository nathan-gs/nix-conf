# Derived sensors for the Network view of the "Server health" dashboard
# (smarthome/dashboards/server-health.yaml), for the one device on it that this
# flake does not publish: the Technicolor CGA modem. That integration is a UI
# config entry, so its sensors cannot be shaped at the source the way
# services/blocky.nix and services/wireguard2mqtt.nix shape theirs.
#
# The modem's overview/devStat endpoint (woody6402/techniclor_cga#4) reports
# 64-bit WAN byte totals — unlike dig_interface's WANStats.Bytes* counters,
# which are 32-bit and clamp at 2**32-1 (~4.3 GB).
#
# Caveat: overview/devStat is a *rolling 30-day window*, not a monotonic
# counter since boot. At the top of each hour (:00), the modem evicts the
# traffic bucket from 30 days earlier, so `wan_received_gb` / `wan_sent_gb`
# step downward whenever an active hour ages out. Because of those hourly
# roll-offs, the monthly/yearly `utility_meter` totals below are approximate
# (they systematically under-count slightly during :00 roll-off ticks where
# evicted bytes offset or exceed that minute's new traffic).
#
# From those two raw byte counters we derive:
#  1. GB-scaled 30-day rolling totals (`wan_received_gb` / `wan_sent_gb`), with
#     device_class data_size so HA still offers per-entity unit conversion.
#  2. Approximate monthly and yearly GB totals (`wan_received_gb_monthly`/
#     `_yearly`, `wan_sent_gb_monthly`/`_yearly`) via `ha.utility_meters`.
#  3. Average downstream/upstream throughput in Mbit/s (`wan_downstream_mbps` /
#     `wan_upstream_mbps`) via HA's `derivative` platform (Δbytes / Δt over each
#     poll window), converted to Mbit/s and guarded against negative spikes on
#     :00 roll-offs and modem reboots.
{ config, lib, pkgs, ha, ... }:
let
  # The modem entity ids genuinely repeat the prefix: the integration slugifies
  # its device name, which is itself the topic-shaped
  # "system/network/router/orange". See the note in the dashboard.
  wanRx = "sensor.system_network_system_network_router_orange_wan_bytes_received";
  wanTx = "sensor.system_network_system_network_router_orange_wan_bytes_sent";
  wanDownMbS = "sensor.system_network_router_orange_wan_downstream_mb_s";
  wanUpMbS = "sensor.system_network_router_orange_wan_upstream_mb_s";

  # Guarded via `availability` on the source being a non-negative number. The
  # modem drops its single session every few hours and its sensors go
  # unavailable until the integration re-logs in; using `availability` marks
  # these unavailable cleanly without emitting template validator errors or
  # utility_meter "unknown" warnings.
  sourceAvailable = source: ''
    {{ states('${source}') | is_number and states('${source}') | float(0) >= 0 }}
  '';

  scaleToGb = source: ''
    {{ (states('${source}') | float(0) / 1000000000) | round(3) }}
  '';

  # Convert MB/s from the derivative helper to Mbit/s (* 8). The >= 0 check in
  # `sourceAvailable` also drops the one-sample negative spike when the modem
  # reboots and its cumulative byte counters reset to zero.
  scaleMbSToMbps = source: ''
    {{ (states('${source}') | float(0) * 8) | round(2) }}
  '';
in
{
  services.home-assistant.config = {
    sensor = [
      {
        platform = "derivative";
        name = "system/network/router/orange.wan_downstream_mb_s";
        unique_id = "system_network_router_orange_wan_downstream_mb_s";
        source = wanRx;
        unit_time = "s";
        unit_prefix = "M";
        round = 4;
      }
      {
        platform = "derivative";
        name = "system/network/router/orange.wan_upstream_mb_s";
        unique_id = "system_network_router_orange_wan_upstream_mb_s";
        source = wanTx;
        unit_time = "s";
        unit_prefix = "M";
        round = 4;
      }
    ];

    utility_meter =
      (ha.utility_meters "system_network_router_orange_wan_received_gb" "sensor.system_network_router_orange_wan_received_gb" [ "monthly" "yearly" ])
      // (ha.utility_meters "system_network_router_orange_wan_sent_gb" "sensor.system_network_router_orange_wan_sent_gb" [ "monthly" "yearly" ])
      // {
        # Lifetime monotonic counters (no reset cycle): snapshot the 30-day
        # rolling GB sensors and accumulate only positive deltas, ignoring
        # hourly :00 roll-offs and modem reboots.
        system_network_router_orange_wan_received_gb_total = {
          source = "sensor.system_network_router_orange_wan_received_gb";
        };
        system_network_router_orange_wan_sent_gb_total = {
          source = "sensor.system_network_router_orange_wan_sent_gb";
        };
      };

    template = [
      {
        sensor = [
          {
            name = "system/network/router/orange.wan_received_gb";
            unique_id = "system_network_router_orange_wan_received_gb";
            unit_of_measurement = "GB";
            device_class = "data_size";
            # Rolling 30-day window that steps downward at :00 when old buckets
            # age out, so this is a measurement rather than total_increasing
            # (total_increasing logs recorder warnings on every roll-off; the
            # utility_meter entities above provide monotonic total_increasing).
            state_class = "measurement";
            icon = "mdi:download";
            availability = sourceAvailable wanRx;
            state = scaleToGb wanRx;
          }
          {
            name = "system/network/router/orange.wan_sent_gb";
            unique_id = "system_network_router_orange_wan_sent_gb";
            unit_of_measurement = "GB";
            device_class = "data_size";
            state_class = "measurement";
            icon = "mdi:upload";
            availability = sourceAvailable wanTx;
            state = scaleToGb wanTx;
          }
          {
            name = "system/network/router/orange.wan_downstream_mbps";
            unique_id = "system_network_router_orange_wan_downstream_mbps";
            unit_of_measurement = "Mbit/s";
            device_class = "data_rate";
            state_class = "measurement";
            icon = "mdi:download-network";
            availability = sourceAvailable wanDownMbS;
            state = scaleMbSToMbps wanDownMbS;
          }
          {
            name = "system/network/router/orange.wan_upstream_mbps";
            unique_id = "system_network_router_orange_wan_upstream_mbps";
            unit_of_measurement = "Mbit/s";
            device_class = "data_rate";
            state_class = "measurement";
            icon = "mdi:upload-network";
            availability = sourceAvailable wanUpMbS;
            state = scaleMbSToMbps wanUpMbS;
          }
        ];
      }
    ];
  };
}
