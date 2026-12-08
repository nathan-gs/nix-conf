# Derived sensors for the Network view of the "Server health" dashboard
# (smarthome/dashboards/server-health.yaml), for the one device on it that this
# flake does not publish: the Technicolor CGA modem. That integration is a UI
# config entry, so its sensors cannot be shaped at the source the way
# services/blocky.nix and services/wireguard2mqtt.nix shape theirs.
#
# The modem's overview/devStat endpoint (woody6402/techniclor_cga#4) reports
# 64-bit cumulative WAN byte totals — unlike dig_interface's WANStats.Bytes*
# counters, which are 32-bit and clamp at 2**32-1 (~4.3 GB).
#
# From those two raw byte counters we derive:
#  1. GB-scaled totals (`wan_received_gb` / `wan_sent_gb`), with device_class
#     data_size so HA still offers per-entity unit conversion in the UI.
#  2. Monthly GB totals (`wan_received_monthly_gb` / `wan_sent_monthly_gb`) via
#     HA's `utility_meter` platform (resets on the 1st of each month and
#     survives modem reboots).
#  3. Average downstream/upstream throughput in Mbit/s (`wan_downstream_mbps` /
#     `wan_upstream_mbps`) via HA's `derivative` platform (Δbytes / Δt over each
#     poll window), converted to Mbit/s and guarded against negative spikes when
#     the modem reboots and resets its counters.
{ config, lib, pkgs, ... }:
let
  # The modem entity ids genuinely repeat the prefix: the integration slugifies
  # its device name, which is itself the topic-shaped
  # "system/network/router/orange". See the note in the dashboard.
  wanRx = "sensor.system_network_system_network_router_orange_wan_total_download";
  wanTx = "sensor.system_network_system_network_router_orange_wan_total_upload";
  wanDownMbS = "sensor.system_network_router_orange_wan_downstream_mb_s";
  wanUpMbS = "sensor.system_network_router_orange_wan_upstream_mb_s";

  # Guarded on the source being a real number. The modem drops its single
  # session every few hours and its sensors go unavailable until the
  # integration re-logs in, so an unguarded `| float / 1e9` would publish 0.0
  # across every gap and put a false flat line in the statistics. Returning
  # nothing at all makes these unavailable exactly when the source is, which is
  # the truthful answer.
  scaleToGb = source: ''
    {% set v = states('${source}') %}
    {% if v not in ['unknown', 'unavailable', 'none', none] and v | float(-1) >= 0 %}
      {{ (v | float(0) / 1000000000) | round(3) }}
    {% endif %}
  '';

  # Convert MB/s from the derivative helper to Mbit/s (* 8). Requiring >= 0
  # also drops the one-sample negative spike when the modem reboots and its
  # cumulative byte counters reset to zero.
  scaleMbSToMbps = source: ''
    {% set v = states('${source}') %}
    {% if v not in ['unknown', 'unavailable', 'none', none] and v | float(-1) >= 0 %}
      {{ (v | float(0) * 8) | round(2) }}
    {% endif %}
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

    utility_meter = {
      system_network_router_orange_wan_received_monthly_gb = {
        source = "sensor.system_network_router_orange_wan_received_gb";
        name = "system/network/router/orange.wan_received_monthly_gb";
        cycle = "monthly";
      };
      system_network_router_orange_wan_sent_monthly_gb = {
        source = "sensor.system_network_router_orange_wan_sent_gb";
        name = "system/network/router/orange.wan_sent_monthly_gb";
        cycle = "monthly";
      };
      system_network_router_orange_wan_received_yearly_gb = {
        source = "sensor.system_network_router_orange_wan_received_gb";
        name = "system/network/router/orange.wan_received_yearly_gb";
        cycle = "yearly";
      };
      system_network_router_orange_wan_sent_yearly_gb = {
        source = "sensor.system_network_router_orange_wan_sent_gb";
        name = "system/network/router/orange.wan_sent_yearly_gb";
        cycle = "yearly";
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
            # The modem's own counters reset when it reboots, so this is a
            # total_increasing for the same reason the WireGuard peer counters
            # are — not a monotonic lifetime total.
            state_class = "total_increasing";
            icon = "mdi:download";
            state = scaleToGb wanRx;
          }
          {
            name = "system/network/router/orange.wan_sent_gb";
            unique_id = "system_network_router_orange_wan_sent_gb";
            unit_of_measurement = "GB";
            device_class = "data_size";
            state_class = "total_increasing";
            icon = "mdi:upload";
            state = scaleToGb wanTx;
          }
          {
            name = "system/network/router/orange.wan_downstream_mbps";
            unique_id = "system_network_router_orange_wan_downstream_mbps";
            unit_of_measurement = "Mbit/s";
            device_class = "data_rate";
            state_class = "measurement";
            icon = "mdi:download-network";
            state = scaleMbSToMbps wanDownMbS;
          }
          {
            name = "system/network/router/orange.wan_upstream_mbps";
            unique_id = "system_network_router_orange_wan_upstream_mbps";
            unit_of_measurement = "Mbit/s";
            device_class = "data_rate";
            state_class = "measurement";
            icon = "mdi:upload-network";
            state = scaleMbSToMbps wanUpMbS;
          }
        ];
      }
    ];
  };
}
