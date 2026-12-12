{ config, pkgs, lib, ha, ... }:

let
  autoWantedHeader = import ./temperature_sets.nix;

  # The WTW pre-heater is driven by the inlet air-quality sensor (an IKEA
  # VINDSTYRKA in the duct directly after the heater). It reads the true
  # temperature without the Itho NTC's bias, which grows in the cold
  # (2.9 °C at 2 °C outside, 5.0 at -1 °C) and made any raw-reading line
  # drift. Being right after the heater it is also the feedback that ends a
  # burst. It reports whole degrees about every 3 minutes, hence a degree of
  # hysteresis: on at or below wtwOnAtOrBelow, off at or above
  # wtwOffAtOrAbove, unchanged in between. On at 0 starts the heater at a
  # true ≤ 0.5 °C, before the Itho's frost protection at a true -0.5 °C
  # (itho_temperature_offset.nix).
  wtwOnAtOrBelow = 0;
  wtwOffAtOrAbove = 2;

  # Fallback only, while the inlet sensor is unavailable (z2m expires it
  # after an hour of silence): the old rule on the Itho's own reading.
  # How far above the Itho's frost setpoint (its own raw reading) the WTW
  # pre-heater starts. Both are on the same biased NTC, so this gap does not
  # depend on the bias. The setpoint sits at a true -0.5 °C
  # (itho_temperature_offset.nix), so 1.0 starts the heater at a true
  # ~0.5 °C. That is enough: running, the heater lifts the air several °C
  # and catches up within one burst (on 2026-11-15 the reading never fell
  # more than ~0.1 °C below the line between bursts). 2.0 would have cycled
  # it 9.2 h on the night of 2026-11-22 against 3.6 h, all of it eating
  # into the car charger's capacity-peak headroom.
  frostHeaterMargin = 1.0;

  # The pre-heater only runs while it is this cold outside. The raw line
  # above drifts up in real terms when it is milder, because the NTC's bias
  # shrinks as it warms: on 2026-11-23 the frost setting was 4.5 after a
  # -2.6 °C night, the Itho read 5.9 at 2.6 °C outside, and the heater kept
  # cycling at a third on-time with 1-2 °C outside, where frost is impossible.
  # The outdoor sensor is not heated by the pre-heater, so this guard needs
  # no bias handling.
  frostHeaterOutdoorBelow = 1.0;

  automateTurnOn = v:
    {
      id = "${v}_turn_on";
      alias = "${v}.turn_on";
      trigger = [
        {
          platform = "state";
          entity_id = "binary_sensor.${v}_target";
          to = "on";
        }
      ];
      # Never re-energise a heater while a fire alarm is active. Without this the
      # fire automation's turn-off would be undone at the next target transition.
      # See smarthome/air_quality/fire_alarm.nix and docs/fire-alarms.md.
      condition = [
        {
          condition = "state";
          entity_id = "input_boolean.fire_alarm_active";
          state = "off";
        }
      ];
      action = [
        {
          service = "switch.turn_on";
          target.entity_id = "switch.${v}";
        }
      ];
      mode = "single";
    };

  automateTurnOff = v:
    {
      id = "${v}_turn_off";
      alias = "${v}.turn_off";
      trigger = [
        {
          platform = "state";
          entity_id = "binary_sensor.${v}_target";
          to = "off";
        }
      ];
      action = [
        {
          service = "switch.turn_off";
          target.entity_id = "switch.${v}";
        }
      ];
      mode = "single";
    };

in
{

  services.home-assistant.config = {

    template = [
      {
        binary_sensor = [
          {
            name = "system/wtw/metering_plug/verwarming_target";
            unique_id = "system_wtw_metering_plug_verwarming_target";
            state = ''
              {% set inlet = states('sensor.system_wtw_air_quality_inlet_temperature') | float(none) %}
              {% if inlet is not none %}
                {# True temperature right after the heater, with hysteresis
                   (see wtwOnAtOrBelow). Also the overheating guard. #}
                {% if inlet >= 41 %}
                  false
                {% elif inlet <= ${toString wtwOnAtOrBelow} %}
                  true
                {% elif inlet >= ${toString wtwOffAtOrAbove} %}
                  false
                {% else %}
                  {{ is_state(this.entity_id, 'on') }}
                {% endif %}
              {% else %}
                {# Inlet sensor down: compare in the Itho's own (biased)
                   reading against its own frost setpoint, so the NTC's
                   offset cancels out, and only while it is cold outside. A
                   missing outdoor reading allows the heater: frost
                   protection must not depend on one sensor being up. #}
                {% set inlet_temp_wtw = states('sensor.itho_wtw_inlet_temperature_raw') | float(5) %}
                {% set frost_setpoint = states('sensor.itho_wtw_setting_frost_temperature') | float(3.5) %}
                {% set cold_outside = states('sensor.outdoor_temperature') | float(0) < ${toString frostHeaterOutdoorBelow} %}
                {{ inlet_temp_wtw < frost_setpoint + ${toString frostHeaterMargin} and cold_outside }}
              {% endif %}
            '';
            device_class = "heat";
            delay_off = "00:00:10";
          }
          {
            name = "floor0/living/metering_plug/verwarming_target";
            unique_id = "floor0_living_metering_plug_verwarming_target";
            state = ''
              ${autoWantedHeader}
              {% set sensor = states('sensor.floor0_living_metering_plug_verwarming_power') | float(0) %}
              {% set house_return = states('sensor.electricity_grid_returned_power_min_1m') | float(0) %}
              {% set indoor_temp = states('sensor.floor0_living_temperature') | float(21) %}
              {% set power_available = (house_return + sensor) %}
              {% set solar_remaining = states('sensor.energy_production_today_remaining') | float(0) %}
              {% set solar_power = states('sensor.electricity_solar_power') | int(0) %}
              {% set battery = states('sensor.system_house_pv_battery_soc') | int(0) %}
              {% set battery_charged = battery > 85 %}
              {% set solar_power_available = (solar_power - 760 - 250) > 0 %}
              {% set start_on_solar = battery_charged and solar_power_available %}
              {% set use_electric = is_state('binary_sensor.heating_use_electric', 'on') %}
              {% set needs_heating = (states('sensor.floor0_living_temperature_diff_wanted') | float(0)) > 0.7 %}
              {# Far away: export surplus only. start_on_solar may draw on the
                 battery, which is left alone while nobody is around. #}
              {% if (power_available > 760 or (start_on_solar and not far_away)) and indoor_temp < temperature_max %}
                true
              {% elif far_away %}
                false
              {% elif needs_heating and use_electric %}
                true
              {% else %}
                false
              {% endif %}
            '';
            device_class = "heat";
            delay_on = "00:02:00";
            delay_off = ''
              {% set power_not_near_max_threshold = not(states('binary_sensor.electricity_delivery_power_near_max_threshold') | bool(false)) %}
              {{ "00:02:00" if power_not_near_max_threshold else "00:00:00" }}
            '';
          }
          {
            name = "floor1/nikolai/metering_plug/verwarming_target";
            unique_id = "floor1_nikolai_metering_plug_verwarming_target";
            state = ''
              ${autoWantedHeader}
              {% set sensor = states('sensor.floor1_nikolai_metering_plug_verwarming_power') | float(0) %}
              {% set house_return = states('sensor.electricity_grid_returned_power_min_1m') | float(0) %}
              {% set indoor_temp = states('sensor.floor1_nikolai_temperature') | float(21) %}
              {% set power_available = (house_return + sensor) %}
              {% set needs_heating = (states('sensor.floor1_nikolai_temperature_diff_wanted') | float(0)) > 0.7 %}
              {% set use_electric = is_state('binary_sensor.heating_use_electric', 'on') %}
              {# Export surplus heats even when far away; the grid never does. #}
              {% if power_available > 750 and indoor_temp < temperature_max %}
                true
              {% elif far_away %}
                false
              {% elif needs_heating and use_electric %}
                true
              {% else %}
                false
              {% endif %}
            '';
            device_class = "heat";
            delay_on = ''
              {% set needs_heating = (states('sensor.floor1_nikolai_temperature_diff_wanted') | float(0)) > 0.7 %}
              {% set use_electric = is_state('binary_sensor.heating_use_electric', 'on') %}
              {% if use_electric and needs_heating %}
                00:00:00
              {% else %}
                00:02:00
              {% endif %}
            '';
            delay_off = ''
              {% set power_not_near_max_threshold = not(states('binary_sensor.electricity_delivery_power_near_max_threshold') | bool(false)) %}
              {{ "00:02:00" if power_not_near_max_threshold else "00:00:00" }}
            '';
          }
          {
            name = "floor0/bureau/metering_plug/verwarming_target";
            unique_id = "floor0_bureau_metering_plug_verwarming_target";
            state = ''
              ${autoWantedHeader}
              {% set sensor = states('sensor.floor0_bureau_metering_plug_verwarming_power') | float(0) %}
              {% set house_return = states('sensor.electricity_grid_returned_power_min_1m') | float(0) %}
              {% set indoor_temp = states('sensor.floor0_bureau_temperature') | float(21) %}
              {% set power_available = (house_return + sensor) %}      
              {% set needs_heating = (states('sensor.floor0_bureau_temperature_diff_wanted') | float(0)) > 0.7 %}
              {% set use_electric = is_state('binary_sensor.heating_use_electric', 'on') %}
              {# Export surplus heats even when far away; the grid never does. #}
              {% if power_available > 700 and indoor_temp < temperature_max %}
                true
              {% elif far_away %}
                false
              {% elif needs_heating and use_electric %}
                true
              {% else %}
                false
              {% endif %}
            '';
            device_class = "heat";
            delay_on = ''
              {% set needs_heating = (states('sensor.floor0_bureau_temperature_diff_wanted') | float(0)) > 0.7 %}
              {% set use_electric = is_state('binary_sensor.heating_use_electric', 'on') %}
              {% if use_electric and needs_heating %}
                00:00:00
              {% else %}
                00:02:30
              {% endif %}
            '';
            delay_off = ''
              {% set power_not_near_max_threshold = not(states('binary_sensor.electricity_delivery_power_near_max_threshold') | bool(false)) %}
              {{ "00:02:00" if power_not_near_max_threshold else "00:00:00" }}
            '';
          }
          {
            name = "floor1/badkamer/metering_plug/verwarming_target";
            unique_id = "floor1_badkamer_metering_plug_verwarming_target";
            state = ''
              ${autoWantedHeader}
              {% set needs_heating = (states('sensor.floor1_badkamer_temperature_diff_wanted') | float(0)) > 0.7 %}
              {% set use_electric = is_state('binary_sensor.heating_use_electric', 'on') %}
              {% if needs_heating and use_electric %}
                true
              {% else %}
                false
              {% endif %}
            '';
            device_class = "heat";
            delay_on = ''
              {% set needs_heating = (states('sensor.floor1_badkamer_temperature_diff_wanted') | float(0)) > 0.7 %}
              {% set use_electric = is_state('binary_sensor.heating_use_electric', 'on') %}
              {% if use_electric and needs_heating %}
                00:00:00
              {% else %}
                00:03:00
              {% endif %}
            '';
            delay_off = ''
              {% set power_not_near_max_threshold = not(states('binary_sensor.electricity_delivery_power_near_max_threshold') | bool(false)) %}
              {{ "00:02:00" if power_not_near_max_threshold else "00:00:00" }}
            '';
          }
        ];
      }
    ];

    # Auxiliary is the solar-dump heaters (living, bureau, Nikolai). Sun is
    # assigned here before the car charger: grid import is absorbed by the car
    # first, and only the leftover import is this group's grid share.
    powercalc.sensors = [
      {
        create_group = "electric_heating_auxiliary";
        entities = [
          {
            power_sensor_id = "sensor.floor0_living_metering_plug_verwarming_power";
            energy_sensor_id = "sensor.floor0_living_metering_plug_verwarming_energy";
          }
          {
            power_sensor_id = "sensor.floor0_bureau_metering_plug_verwarming_power";
            energy_sensor_id = "sensor.floor0_bureau_metering_plug_verwarming_energy";
          }
          {
            power_sensor_id = "sensor.floor1_nikolai_metering_plug_verwarming_power";
            energy_sensor_id = "sensor.floor1_nikolai_metering_plug_verwarming_energy";
          }
        ];
      }
      {
        name = "electric_heating_auxiliary_solar";
        unique_id = "electric_heating_auxiliary_solar";
        entity_id = "sensor.dummy";
        fixed.power = ''
          {% set import_from_grid = states('sensor.electricity_grid_consumed_power') | float(1500) %}
          {% set heating = states('sensor.electric_heating_auxiliary_power') | float(0) %}
          {% set car = states('sensor.car_charger_power') | float(0) %}
          {% set solar_pool = heating + car - import_from_grid %}
          {% if solar_pool < 0 %}
            {% set solar_pool = 0 %}
          {% endif %}
          {% set power = min(heating, solar_pool) %}
          {{ power }}
        '';
        create_utility_meters = true;
        utility_meter_types = [ "hourly" "daily" "monthly" ];
      }
      {
        name = "electric_heating_auxiliary_grid";
        unique_id = "electric_heating_auxiliary_grid";
        entity_id = "sensor.dummy";
        fixed.power = ''
          {% set import_from_grid = states('sensor.electricity_grid_consumed_power') | float(1500) %}
          {% set heating = states('sensor.electric_heating_auxiliary_power') | float(0) %}
          {% set car = states('sensor.car_charger_power') | float(0) %}
          {% set grid_left = import_from_grid - car %}
          {% if grid_left < 0 %}
            {% set grid_left = 0 %}
          {% endif %}
          {% set power = min(heating, grid_left) %}
          {{ power }}
        '';
        create_utility_meters = true;
        utility_meter_types = [ "hourly" "daily" "monthly" ];
      }
      {
        create_group = "electric_heating";
        entities = [
          {
            power_sensor_id = "sensor.floor0_living_metering_plug_verwarming_power";
            energy_sensor_id = "sensor.floor0_living_metering_plug_verwarming_energy";
          }
          {
            power_sensor_id = "sensor.floor0_bureau_metering_plug_verwarming_power";
            energy_sensor_id = "sensor.floor0_bureau_metering_plug_verwarming_energy";
          }
          {
            power_sensor_id = "sensor.floor1_nikolai_metering_plug_verwarming_power";
            energy_sensor_id = "sensor.floor1_nikolai_metering_plug_verwarming_energy";
          }
          {
            power_sensor_id = "sensor.floor1_badkamer_metering_plug_verwarming_power";
            energy_sensor_id = "sensor.floor1_badkamer_metering_plug_verwarming_energy";
          }
          {
            power_sensor_id = "sensor.system_wtw_metering_plug_verwarming_power";
            energy_sensor_id = "sensor.system_wtw_metering_plug_verwarming_energy";
          }
        ];
      }
    ];

    "automation manual" = []
      ++ map (v: automateTurnOn v) [ "system_wtw_metering_plug_verwarming" "floor0_living_metering_plug_verwarming" "floor0_bureau_metering_plug_verwarming" "floor1_nikolai_metering_plug_verwarming" "floor1_badkamer_metering_plug_verwarming"]
      ++ map (v: automateTurnOff v) [ "system_wtw_metering_plug_verwarming" "floor0_living_metering_plug_verwarming" "floor0_bureau_metering_plug_verwarming" "floor1_nikolai_metering_plug_verwarming" "floor1_badkamer_metering_plug_verwarming"];

  };

}
