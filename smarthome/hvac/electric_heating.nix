{ config, pkgs, lib, ha, ... }:

let
  autoWantedHeader = import ./temperature_sets.nix;

  # The WTW pre-heater. Its target is judged in *true* temperature (see the
  # binary sensor below): the Itho's own intake NTC read 4.1 °C on the night
  # of 2026-11-22 while the air was at 0 °C, so a trigger on the raw reading
  # against the Itho's setpoint never fired.
  wtwHeater = "system_wtw_metering_plug_verwarming";
  # True inlet temperature below which the heater starts: the frost setpoint
  # itho_temperature_offset.nix aims for (1.0 °C) plus the same 0.5 °C head
  # start the raw-based rule used to have.
  wtwOnBelow = 1.5;
  # What 500 W does to the airflow at the medium fan speed: ~0.6 °C
  # (measured 2026-11-15: the downstream NTC rose 4.45 → 5.05 within a
  # minute). Down to wtwOnBelow - wtwLift the heater can reach the line and
  # the feedback loop below (a burst ends when the target clears) gives it a
  # proportional duty by itself, up to continuous.
  wtwLift = 0.6;
  # Below that the target can never clear, and a plain loop would run the
  # heater until morning for a lift that falls short anyway. So each burst is
  # capped at wtwMaxOn minutes and followed by a cooldown that grows with the
  # part of the deficit the heater cannot cover: wtwCooldownPerDeg minutes
  # per °C of (wtwOnBelow - wtwLift - inlet). At 0 °C that is 3.6 min off per
  # 2 on (36 %, ≈180 W); at -1 °C 7.6 min (21 %). The burst must outlast the
  # ~1 min the NTC needs to see the heater, or the feedback never gets to
  # end one; 2 min keeps a margin, 1 would not.
  wtwMaxOn = 2;
  wtwCooldownPerDeg = 4;
  # Colder than this the heater cannot keep the Itho out of frost protection
  # no matter what, so it is not worth running at all.
  wtwOffBelow = -1.5;

  wtwInlet = "sensor.itho_wtw_inlet_temperature_corrected";

  fireAlarmOff = {
    condition = "state";
    entity_id = "input_boolean.fire_alarm_active";
    state = "off";
  };

  wtwTurnOn = {
    id = "${wtwHeater}_turn_on";
    alias = "${wtwHeater}.turn_on";
    trigger = [
      {
        platform = "state";
        entity_id = "binary_sensor.${wtwHeater}_target";
        to = "on";
      }
      # A restart mid-cycle kills the loop below with the heater possibly on;
      # pick it up again (or let the turn_off automation's backstop end it).
      {
        platform = "homeassistant";
        event = "start";
      }
    ];
    condition = [
      {
        condition = "state";
        entity_id = "binary_sensor.${wtwHeater}_target";
        state = "on";
      }
      fireAlarmOff
    ];
    action = [
      {
        repeat = {
          # Re-checked every cycle so a fire alarm raised mid-loop is not
          # undone by the next turn_on (see automateTurnOn).
          "while" = [
            {
              condition = "state";
              entity_id = "binary_sensor.${wtwHeater}_target";
              state = "on";
            }
            fireAlarmOff
          ];
          sequence = [
            {
              # Judged before the burst, while the NTC still reads the
              # unheated air; right after a burst it would read ~wtwLift
              # too warm and shorten every cooldown.
              variables.cooldown = ''
                {% set inlet = states('${wtwInlet}') | float(${toString wtwOnBelow}) %}
                {% set unreachable = ${toString wtwOnBelow} - ${toString wtwLift} - inlet %}
                {{ ([0, unreachable * ${toString wtwCooldownPerDeg} * 60] | max) | int }}
              '';
            }
            {
              service = "switch.turn_on";
              target.entity_id = "switch.${wtwHeater}";
            }
            {
              # Normal end of a burst: the heated air clears the target
              # (the NTC downstream of the heater sees it within a minute).
              wait_for_trigger = [
                {
                  platform = "state";
                  entity_id = "binary_sensor.${wtwHeater}_target";
                  to = "off";
                }
              ];
              timeout.minutes = wtwMaxOn;
              continue_on_timeout = true;
            }
            {
              # Target cleared: the turn_off automation has it. Target held
              # within reach of the line (cooldown 0): just re-arm the wait,
              # the heater keeps running. Otherwise the capped burst is over.
              "if" = [
                {
                  condition = "state";
                  entity_id = "binary_sensor.${wtwHeater}_target";
                  state = "on";
                }
                { condition = "template"; value_template = "{{ cooldown > 0 }}"; }
              ];
              "then" = [
                {
                  service = "switch.turn_off";
                  target.entity_id = "switch.${wtwHeater}";
                }
                { delay = "{{ cooldown }}"; }
              ];
            }
          ];
        };
      }
      {
        # Loop left because the target cleared or a fire alarm came up:
        # either way the heater must be off.
        service = "switch.turn_off";
        target.entity_id = "switch.${wtwHeater}";
      }
    ];
    mode = "single";
  };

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
              {% set inlet_temp_aq = states('sensor.system_wtw_air_quality_inlet_temperature') | float(5) %}
              {% set raw = states('sensor.itho_wtw_inlet_temperature_raw') | float(none) %}
              {# True temperature of the air entering the unit
                 (ventilation.nix). The Itho's intake NTC is downstream of the
                 heater but reads warm by a bias that grows in the cold
                 (≈2.5 °C averaged over a week, ≈4.5 °C at 0 °C): too much
                 for the setpoint-shifting in itho_temperature_offset.nix to
                 absorb, which is why the old raw-vs-setpoint rule missed the
                 2026-11-22 frost night by 0.1 °C. Quiet, the corrected value
                 is the outdoor temperature; while the heater runs it follows
                 the heated air, which is the feedback that ends a burst. #}
              {% set inlet = states('${wtwInlet}') | float(5) %}
              {# Safety net in the Itho's own terms: never let its frost
                 protection trip before the heater starts, whatever the bias. #}
              {% set frost_setpoint = states('sensor.itho_wtw_setting_frost_temperature') | float(3.5) %}
              {% set itho_near_frost = raw is not none and raw < frost_setpoint + 0.5 %}
              {% set not_overheating = inlet_temp_aq < 41 %}
              {# Below wtwOffBelow the heater cannot make a difference. #}
              {% set worth_it = inlet >= ${toString wtwOffBelow} %}
              {% if (inlet < ${toString wtwOnBelow} or itho_near_frost) and worth_it and not_overheating %}
                true
              {% else %}
                false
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
            delay_on = ''
              00:02:00              
            '';            
            delay_off.seconds = 120;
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

    "automation manual" = [ wtwTurnOn ]
      ++ map (v: automateTurnOn v) [ "floor0_living_metering_plug_verwarming" "floor0_bureau_metering_plug_verwarming" "floor1_nikolai_metering_plug_verwarming" "floor1_badkamer_metering_plug_verwarming"]
      ++ map (v: automateTurnOff v) [ wtwHeater "floor0_living_metering_plug_verwarming" "floor0_bureau_metering_plug_verwarming" "floor1_nikolai_metering_plug_verwarming" "floor1_badkamer_metering_plug_verwarming"];

  };

}
