{ config, pkgs, lib, ha, ... }:

let
  # Zigbee devices marked `disabled = true` in smarthome/devices keep their HA
  # entities (z2m still publishes discovery for them), permanently unavailable.
  # Every entity id is `<domain>.<z2m object_id>[_<feature>]`, or the ieee for
  # entities HA registered before the device got its friendly name.
  disabledZigbee = lib.concatMap (v: [ "${v.floor}_${v.zone}_${v.type}_${v.name}" v.ieee ])
    (builtins.filter (v: v.disabled or false) (import ../devices));
  rejectDisabledZigbee = lib.optionalString (disabledZigbee != [ ])
    "|rejectattr('entity_id', 'match', '^[a-z_]+\\.(${lib.concatStringsSep "|" disabledZigbee})(_|$)')";

  # Entity-id substrings ignored by unavailable_entities (entities that are
  # permanently unknown/unavailable by design — e.g. z2m config switches,
  # unused DSMR/ebusd fields, seasonal/removed devices).
  ignoredSubstrings = [
    "dsmr_current"
    "dsmr_day"
    "dsmr_consumption_gas_currently"
    "dsmr_consumption_gas_read_at"
    "dsmr_consumption_quarter_hour_peak_electricity_read"
    "dsmr_reading_electricity_delivered_2_cost_2"
    "dsmr_meter_stats_"
    "dsmr_reading_electricity_delivered_1_cost_2"
    "dsmr_reading_extra_device_delivered"
    "dsmr_reading_timestamp"
    "_lock"
    "_indicator_mode"
    "_power_on_behavior"
    "botje_energy_meter"
    "botje_power_meter"
    "dishwasher_end_time"
    "dishwasher_start_time"
    "ebusd_370_b51000tempdesiredloadingpump"
    "ebusd_370_cctimer_"
    "ebusd_370_hctimer_"
    "ebusd_370_hwctimer_"
    "ebusd_bai_setmode_hwcflowtempdesired"
    "ebusd_bai_status01_temp1_3"
    "ebusd_bai_status01_temp2"
    "ebusd_bai_status16"
    "ebusd_bai_status_"
    "ebusd_bai_vortexflowsensor"
    "openweathermap_dew_point"
    "openweathermap_forecast_temperature_low"
    "openweathermap_uv_index"
    "plex_"
    "nkeys_"
    "floor1_fen_window_"
    "floor1_nikolai_temperature_na_battery_low"
    "garden_garden_temperature_noordkant_battery_low"
    "garden_garden_temperature_grasmaaier_battery_low"
    "floor1_fen_metering_plug_deken"
    "floor0_keuken_sonos"
    "garden_garden_plug_pomp"
    "all_standby_power"
    "_battery_range"
    "_countdown"
    "zigbee2mqtt_bridge_permit_join_timeout"
    "irceline_linkeroever"
    "device_tracker"
    "_internet_access"
    "_window_"
    "conversation.home_assistant"
    "sensor.irceline_"
    "_fire_alarm_main_alarm"
    "_test_mode_timeout"
    "_fire_alarm_main_buzzer"
    "_fire_alarm_main_selftest"
    "_fire_alarm_main_test"
    "_linkage_alarm_state"
    "sensor.garden_garden_button_pomp_battery"
    "indego_325608617"
    "spotify_"
    "sensor.all_standby_energy"
    "_power_outage_memory"
    "sensor.electricity_cost_engie_drive_offpeak_kwh_energycomponent"
    "sensor.electricity_cost_engie_drive_peak_kwh_energycomponent"
    "sensor.gas_cost_engie_drive_kwh_energycomponent"
    "electricity_cost_octa"
    "gas_cost_octa"
    "floor0_living_rtv_"
    "ohme_home_go_target_percentage"
    "ohme_home_go_ct_reading"
    "ohme_home_go_next_charge_slot_end"
    "ohme_home_go_next_charge_slot_start"
    "ohme_home_go_charge_mode"
    "ohme_home_go_charge_slots"
    "sensor.x1_xdrive30e_remaining_fuel"
    "sensor.backup_"
    "sensor.floor1_roaming_metering_plug_airco"
    "select.botje_lamp"
    "sensor.x1_xdrive30e_charging_end_time"
    "sensor.ebusd_bai_modulationtempdesired"
    "_led_sync_mode_"
    "_led_state"
    "floor1_fen_metering_plug_airco"
    "_calibration"
    "binary_sensor.system_car_charger_connectivity"
    "0xa4c1381f8ccf7230"
    "botje"
    "number.system_car_charger_timer"
    "dishwasher_"
    "sensor.floor1_bluetooth_proxy_internal_temperature"
    "sensor.audi_a6_sportback_e_tron_api_requests_remaining"
    "_type_button"
    "_led_color"
    "sensor.afvalbeheer_recycleapp_grofvuil"
    "_do_not_disturb"
    "_action_reporting"
    "switch.floor0_living_light_switch_raam_zuid_led_enable"
    "sensor.audi_a6_sportback_e_tron_charging_complete_time"
    "sensor.audi_a6_sportback_e_tron_charging_rate"
    "sensor.audi_a6_sportback_e_tron_service_inspection_time"
    "sensor.audi_a6_sportback_e_tron_shortterm_trip_"
    "sensor.audi_a6_sportback_e_tron_longterm_trip_"
    "light.floor0_living_light_tv"
    "switch.fritz_box_7530_ax_port_forward_wireguard"
    "sensor.fritz_box_7530_ax_cpu_temperature"
    "k10_vacuum_16e7"
    "sensor.system_car_charger_current_a"
    "sensor.system_car_charger_power_a"
    "sensor.system_car_charger_voltage_a"
    "_on_grid_"
    "sensor.car_car_a6_last_vehicle_update"
    "sensor.audi_a6_car_"
    "sensor.nphone_p10pro_car_"
    "notify.audi_a6"
    "sensor.car_car_a6_inspection_distance"
  ];

  rejectIgnoredSubstrings =
    let
      pattern = lib.concatMapStringsSep "|"
        (s: builtins.replaceStrings [ "\\" ] [ "\\\\" ] (lib.escapeRegex s))
        ignoredSubstrings;
    in
    lib.optionalString (ignoredSubstrings != [ ])
      "|rejectattr('entity_id', 'search', '${pattern}')";

  # sensor.park_time: Audi Connect 2.5's "Park Time" (registered without the car prefix).
  # No Jinja {# #} comments inside the set block below: it is one statement.
  unavailableEntitiesExpr = ''
    {% set ignore_seconds = 300 %}
    {% set ignore_ts = (now().timestamp() - ignore_seconds)|as_datetime %}
    {% set entities = states
        |rejectattr('domain','in',['button','event','group','input_button','input_text','scene', 'media_player', 'update'])
        |rejectattr('last_changed','ge',ignore_ts)
        ${rejectIgnoredSubstrings}
        |rejectattr('entity_id', 'eq', 'sensor.park_time')
        ${rejectDisabledZigbee}
        |map(attribute='entity_id')|reject('has_value')|list|sort
    %}
  '';

  # Feeds that publish regularly even when the measured value is flat.
  # SOC / total_increasing meters that only tick on change will false-positive.
  staleWatch = [
    { entity_id = "sensor.watermeter_total"; max_age = 36000; }
    { entity_id = "sensor.watermeter_usage_last_minute"; max_age = 36000; }
    { entity_id = "sensor.dsmr_reading_electricity_currently_delivered"; max_age = 300; }
    { entity_id = "sensor.system_house_pv_grid_frequency"; max_age = 900; }
  ];

  staleWatchExpr = ''
    {% set watch = ${builtins.toJSON staleWatch} %}
    {% set ns = namespace(stale=[]) %}
    {% for item in watch %}
      {% set s = states[item.entity_id] %}
      {% if s is not none and s.state not in ['unknown', 'unavailable'] %}
        {% set age = (now() - s.last_updated).total_seconds() %}
        {% if age > item.max_age %}
          {% set ns.stale = ns.stale + [item.entity_id] %}
        {% endif %}
      {% endif %}
    {% endfor %}
  '';
in
{
  services.home-assistant.config = {
    template = [
      {
        # Time-triggered every 30m instead of scanning all states every 60s
        # (ALL_STATES_RATE_LIMIT = 60). State and entity_id share the same
        # expression so count never lags a cycle behind the attribute list.
        trigger = [
          { platform = "time_pattern"; minutes = "/30"; }
          { platform = "homeassistant"; event = "start"; }
        ];
        sensor = [
          # Inspired by
          # https://github.com/jazzyisj/unavailable-entities-sensor/
          {
            name = "system/ha/unavailable_entities";
            unique_id = "system_ha_unavailable_entities";
            state = ''
              ${unavailableEntitiesExpr}
              {{ entities|count }}
            '';
            attributes.entity_id = ''
              ${unavailableEntitiesExpr}
              {{ entities }}
            '';
            icon = "{{ iif(states(this.entity_id)|int(-1) > 0,'mdi:alert-circle','mdi:check-circle') }}";
            state_class = "measurement";
          }
        ];
      }
      # Stuck sensors still report a value (so unavailable_entities misses them).
      # Re-evaluate on a timer: last_updated only freezes when the source is silent.
      # State and entity_id are computed with the same logic (never derive count from
      # state_attr(this…): that lags one cycle and can notify with an empty list).
      {
        trigger = [
          { platform = "time_pattern"; minutes = "/5"; }
          # Skip the immediate start race where entities are not in states yet.
          { platform = "homeassistant"; event = "start"; }
        ];
        sensor = [
          {
            name = "system/ha/stale_entities";
            unique_id = "system_ha_stale_entities";
            state = ''
              ${staleWatchExpr}
              {{ ns.stale | length }}
            '';
            attributes.entity_id = ''
              ${staleWatchExpr}
              {{ ns.stale | sort }}
            '';
            icon = "{{ iif(states(this.entity_id)|int(-1) > 0,'mdi:timer-alert-outline','mdi:timer-check-outline') }}";
            state_class = "measurement";
          }
        ];
      }
    ];

    "automation manual" = [
      (
        ha.automation "system/ha/unavailable_entities.notify"
          {
            triggers = [ (ha.trigger.state "sensor.system_ha_unavailable_entities") ];
            actions = [
              (
                ha.action.conditional
                [
                  (ha.condition.template ''
                    {% set n = states('sensor.system_ha_unavailable_entities') | int(0) %}
                    {% set ids = state_attr('sensor.system_ha_unavailable_entities', 'entity_id') %}
                    {{ n < 1 or ids is none or (ids | count) < 1 }}
                  '')
                ]
                [ (ha.action.persistent_notification.dismiss "system_ha_unavailable_entities") ]
                [ (ha.action.persistent_notification.create "system_ha_unavailable_entities" "Unavailable Entities" ''{{ state_attr('sensor.system_ha_unavailable_entities','entity_id') | default([], true) | join('\n') }}'') ]
              )
            ];
            mode = "queued";
          }
      )
      (
        ha.automation "system/ha/stale_entities.notify"
          {
            triggers = [ (ha.trigger.state "sensor.system_ha_stale_entities") ];
            actions = [
              (
                ha.action.conditional
                [
                  (ha.condition.template ''
                    {% set n = states('sensor.system_ha_stale_entities') | int(0) %}
                    {% set ids = state_attr('sensor.system_ha_stale_entities', 'entity_id') %}
                    {{ n < 1 or ids is none or (ids | count) < 1 }}
                  '')
                ]
                [ (ha.action.persistent_notification.dismiss "system_ha_stale_entities") ]
                [ (ha.action.persistent_notification.create "system_ha_stale_entities" "Stale Sensors" ''{{ state_attr('sensor.system_ha_stale_entities','entity_id') | default([], true) | join('\n') }}'') ]
              )
            ];
            mode = "queued";
          }
      )
    ];

  };
}
