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
in
{
  services.home-assistant.config = {
    template = [
      {
        sensor = [
          # Inspired by
          # https://github.com/jazzyisj/unavailable-entities-sensor/
          {
            name = "system/ha/unavailable_entities";
            unique_id = "system_ha_unavailable_entities";
            state = ''
              {% set entities = state_attr(this.entity_id,'entity_id') %}
              {{ entities|count if entities != none else none }}
            '';
            # TODO: remove nkeys_ floor1_fen_window
            # _do_not_disturb / _action_reporting / raam_zuid_led_enable: zigbee2mqtt config switches it
            # never holds a value for (Tuya bulbs never report do_not_disturb; Niko action_reporting and
            # led_enable are only known after an explicit /get), so they sit `unknown` forever.
            # audi_a6_sportback_e_tron_{shortterm,longterm}_trip_: Audi Connect 2.5.2 (2026-11-11)
            # runs on an Auth0 session that does not serve the legacy trip-data endpoints, so the
            # four trip sensors sit unavailable. Drop those two lines if they come back.
            # sensor.park_time: Audi Connect 2.5's "Park Time" (registered without the car prefix);
            # the position itself is served but this field never is.
            # No Jinja {# #} comments inside the set block below: it is one statement.
            attributes.entity_id = ''
              {% set ignore_seconds = 300 %}
              {% set ignore_ts = (now().timestamp() - ignore_seconds)|as_datetime %}
              {% set entities = states
                  |rejectattr('domain','in',['button','event','group','input_button','input_text','scene', 'media_player', 'update'])
                  |rejectattr('last_changed','ge',ignore_ts) 
                  |rejectattr('entity_id', 'contains', 'dsmr_current')
                  |rejectattr('entity_id', 'contains', 'dsmr_day')
                  |rejectattr('entity_id', 'contains', 'dsmr_consumption_gas_currently')
                  |rejectattr('entity_id', 'contains', 'dsmr_consumption_gas_read_at')
                  |rejectattr('entity_id', 'contains', 'dsmr_consumption_quarter_hour_peak_electricity_read')
                  |rejectattr('entity_id', 'contains', 'dsmr_reading_electricity_delivered_2_cost_2')
                  |rejectattr('entity_id', 'contains', 'dsmr_meter_stats_')
                  |rejectattr('entity_id', 'contains', 'dsmr_reading_electricity_delivered_1_cost_2')
                  |rejectattr('entity_id', 'contains', 'dsmr_reading_extra_device_delivered')
                  |rejectattr('entity_id', 'contains', 'dsmr_reading_timestamp')
                  |rejectattr('entity_id', 'contains', '_lock')
                  |rejectattr('entity_id', 'contains', '_indicator_mode')
                  |rejectattr('entity_id', 'contains', '_power_on_behavior')
                  |rejectattr('entity_id', 'contains', 'botje_energy_meter')
                  |rejectattr('entity_id', 'contains', 'botje_power_meter')
                  |rejectattr('entity_id', 'contains', 'dishwasher_end_time')
                  |rejectattr('entity_id', 'contains', 'dishwasher_start_time')
                  |rejectattr('entity_id', 'contains', 'ebusd_370_b51000tempdesiredloadingpump')
                  |rejectattr('entity_id', 'contains', 'ebusd_370_cctimer_')
                  |rejectattr('entity_id', 'contains', 'ebusd_370_hctimer_')
                  |rejectattr('entity_id', 'contains', 'ebusd_370_hwctimer_')
                  |rejectattr('entity_id', 'contains', 'ebusd_bai_setmode_hwcflowtempdesired')
                  |rejectattr('entity_id', 'contains', 'ebusd_bai_status01_temp1_3')
                  |rejectattr('entity_id', 'contains', 'ebusd_bai_status01_temp2')
                  |rejectattr('entity_id', 'contains', 'ebusd_bai_status16')
                  |rejectattr('entity_id', 'contains', 'ebusd_bai_status_')
                  |rejectattr('entity_id', 'contains', 'ebusd_bai_vortexflowsensor')
                  |rejectattr('entity_id', 'contains', 'openweathermap_dew_point')
                  |rejectattr('entity_id', 'contains', 'openweathermap_forecast_temperature_low')
                  |rejectattr('entity_id', 'contains', 'openweathermap_uv_index')
                  |rejectattr('entity_id', 'contains', 'plex_')
                  |rejectattr('entity_id', 'contains', 'nkeys_') 
                  |rejectattr('entity_id', 'contains', 'floor1_fen_window_') 
                  |rejectattr('entity_id', 'contains', 'floor1_nikolai_temperature_na_battery_low') 
                  |rejectattr('entity_id', 'contains', 'garden_garden_temperature_noordkant_battery_low') 
                  |rejectattr('entity_id', 'contains', 'garden_garden_temperature_grasmaaier_battery_low') 
                  |rejectattr('entity_id', 'contains', 'floor1_fen_metering_plug_deken')                 
                  |rejectattr('entity_id', 'contains', 'floor0_keuken_sonos')
                  |rejectattr('entity_id', 'contains', 'garden_garden_plug_pomp')
                  |rejectattr('entity_id', 'contains', 'all_standby_power')
                  |rejectattr('entity_id', 'contains', '_battery_range')
                  |rejectattr('entity_id', 'contains', '_countdown')
                  |rejectattr('entity_id', 'contains', 'zigbee2mqtt_bridge_permit_join_timeout')                  
                  |rejectattr('entity_id', 'contains', 'irceline_linkeroever')
                  |rejectattr('entity_id', 'contains', 'device_tracker')
                  |rejectattr('entity_id', 'contains', '_internet_access')
                  |rejectattr('entity_id', 'contains', '_window_')
                  |rejectattr('entity_id', 'contains', 'conversation.home_assistant')
                  |rejectattr('entity_id', 'contains', 'sensor.irceline_')
                  |rejectattr('entity_id', 'contains', '_fire_alarm_main_alarm')
                  |rejectattr('entity_id', 'contains', '_test_mode_timeout')
                  |rejectattr('entity_id', 'contains', '_fire_alarm_main_buzzer')
                  |rejectattr('entity_id', 'contains', '_fire_alarm_main_selftest')
                  |rejectattr('entity_id', 'contains', '_fire_alarm_main_test')
                  |rejectattr('entity_id', 'contains', '_linkage_alarm_state')
                  |rejectattr('entity_id', 'contains', 'sensor.garden_garden_button_pomp_battery')
                  |rejectattr('entity_id', 'contains', 'indego_325608617')
                  |rejectattr('entity_id', 'contains', 'spotify_')
                  |rejectattr('entity_id', 'contains', 'sensor.all_standby_energy')
                  |rejectattr('entity_id', 'contains', '_power_outage_memory')
                  |rejectattr('entity_id', 'contains', 'sensor.electricity_cost_engie_drive_offpeak_kwh_energycomponent')
                  |rejectattr('entity_id', 'contains', 'sensor.electricity_cost_engie_drive_peak_kwh_energycomponent')
                  |rejectattr('entity_id', 'contains', 'sensor.gas_cost_engie_drive_kwh_energycomponent')
                  |rejectattr('entity_id', 'contains', 'electricity_cost_octa')
                  |rejectattr('entity_id', 'contains', 'gas_cost_octa')
                  |rejectattr('entity_id', 'contains', 'floor0_living_rtv_')
                  |rejectattr('entity_id', 'contains', 'ohme_home_go_target_percentage')
                  |rejectattr('entity_id', 'contains', 'ohme_home_go_ct_reading')
                  |rejectattr('entity_id', 'contains', 'ohme_home_go_next_charge_slot_end')
                  |rejectattr('entity_id', 'contains', 'ohme_home_go_next_charge_slot_start')                
                  |rejectattr('entity_id', 'contains', 'ohme_home_go_charge_mode')                
                  |rejectattr('entity_id', 'contains', 'ohme_home_go_charge_slots')                
                  |rejectattr('entity_id', 'contains', 'sensor.x1_xdrive30e_remaining_fuel')
                  |rejectattr('entity_id', 'contains', 'sensor.backup_')                  
                  |rejectattr('entity_id', 'contains', 'sensor.floor1_roaming_metering_plug_airco')       
                  |rejectattr('entity_id', 'contains', 'select.botje_lamp')                  
                  |rejectattr('entity_id', 'contains', '_rtv_na_away_setting')                  
                  |rejectattr('entity_id', 'contains', 'sensor.x1_xdrive30e_charging_end_time')
                  |rejectattr('entity_id', 'contains', 'sensor.ebusd_bai_modulationtempdesired')
                  |rejectattr('entity_id', 'contains', '_led_sync_mode_')
                  |rejectattr('entity_id', 'contains', '_led_state')
                  |rejectattr('entity_id', 'contains', 'floor1_fen_metering_plug_airco')
                  |rejectattr('entity_id', 'contains', '_calibration')
                  |rejectattr('entity_id', 'contains', 'binary_sensor.system_car_charger_connectivity')
                  |rejectattr('entity_id', 'contains', '0xa4c1381f8ccf7230')
                  |rejectattr('entity_id', 'contains', 'botje')
                  |rejectattr('entity_id', 'contains', 'number.system_car_charger_timer')
                  |rejectattr('entity_id', 'contains', 'dishwasher_')
                  |rejectattr('entity_id', 'contains', 'sensor.floor1_bluetooth_proxy_internal_temperature')
                  |rejectattr('entity_id', 'contains', 'sensor.audi_a6_sportback_e_tron_api_requests_remaining')
                  |rejectattr('entity_id', 'contains', '_type_button')
                  |rejectattr('entity_id', 'contains', '_led_color')
                  |rejectattr('entity_id', 'contains', 'sensor.afvalbeheer_recycleapp_grofvuil')
                  |rejectattr('entity_id', 'contains', '_do_not_disturb')
                  |rejectattr('entity_id', 'contains', '_action_reporting')
                  |rejectattr('entity_id', 'contains', 'switch.floor0_living_light_switch_raam_zuid_led_enable')
                  |rejectattr('entity_id', 'contains', 'sensor.audi_a6_sportback_e_tron_charging_complete_time')
                  |rejectattr('entity_id', 'contains', 'sensor.audi_a6_sportback_e_tron_charging_rate')
                  |rejectattr('entity_id', 'contains', 'sensor.audi_a6_sportback_e_tron_service_inspection_time')
                  |rejectattr('entity_id', 'contains', 'sensor.audi_a6_sportback_e_tron_shortterm_trip_')
                  |rejectattr('entity_id', 'contains', 'sensor.audi_a6_sportback_e_tron_longterm_trip_')
                  |rejectattr('entity_id', 'eq', 'sensor.park_time')
                  |rejectattr('entity_id', 'contains', 'light.floor0_living_light_tv')
                  |rejectattr('entity_id', 'contains', 'switch.fritz_box_7530_ax_port_forward_wireguard')
                  |rejectattr('entity_id', 'contains', 'sensor.fritz_box_7530_ax_cpu_temperature')
                  |rejectattr('entity_id', 'contains', 'k10_vacuum_16e7')
                  |rejectattr('entity_id', 'contains', 'sensor.system_car_charger_current_a')
                  |rejectattr('entity_id', 'contains', 'sensor.system_car_charger_power_a')
                  |rejectattr('entity_id', 'contains', 'sensor.system_car_charger_voltage_a')
                  |rejectattr('entity_id', 'contains', '_on_grid_')
                  |rejectattr('entity_id', 'contains', 'sensor.car_car_a6_last_vehicle_update')
                  |rejectattr('entity_id', 'contains', 'sensor.audi_a6_car_')
                  |rejectattr('entity_id', 'contains', 'sensor.nphone_p10pro_car_')
                  |rejectattr('entity_id', 'contains', 'notify.audi_a6')
                  |rejectattr('entity_id', 'contains', 'sensor.car_car_a6_inspection_distance')
                  
                  ${rejectDisabledZigbee}
              %}
              {{ entities|map(attribute='entity_id')|reject('has_value')|list|sort }}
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
              {# Only include feeds that publish regularly even when the measured value is flat.
                 SOC / total_increasing meters that only tick on change will false-positive.
                 Missing/unknown/unavailable are handled by unavailable_entities; only flag
                 entities that still have a value but last_updated is too old. #}
              {% set watch = [
                {'entity_id': 'sensor.watermeter_total', 'max_age': 36000},
                {'entity_id': 'sensor.watermeter_usage_last_minute', 'max_age': 36000},
                {'entity_id': 'sensor.dsmr_reading_electricity_currently_delivered', 'max_age': 300},
                {'entity_id': 'sensor.system_house_pv_grid_frequency', 'max_age': 900},
              ] %}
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
              {{ ns.stale | length }}
            '';
            attributes.entity_id = ''
              {% set watch = [
                {'entity_id': 'sensor.watermeter_total', 'max_age': 36000},
                {'entity_id': 'sensor.watermeter_usage_last_minute', 'max_age': 36000},
                {'entity_id': 'sensor.dsmr_reading_electricity_currently_delivered', 'max_age': 300},
                {'entity_id': 'sensor.system_house_pv_grid_frequency', 'max_age': 900},
              ] %}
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
                [ (ha.action.persistent_notification.create "system_ha_stale_entities" "Stale Sensors" ''{{ state_attr('sensor.system_ha_stale_entities','entity_id')|join('\n') }}'') ]
              )
            ];
            mode = "queued";
          }
      )
    ];


  };
}
