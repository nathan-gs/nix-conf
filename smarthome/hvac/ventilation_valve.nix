{ config, pkgs, lib, ha, ... }:

let
  # Match house/co2/episode in ventilation.nix: a room enters a high-CO2
  # episode at >= 1000 ppm and stays latched until it clears below 900 ppm.
  co2HighOn = 1000;
  co2HighOff = 900;

  # Deadband (ppm) when living and bureau/fen are simultaneously in a high-CO2
  # episode, so SwitchBot NDIR jitter (~5-15 ppm) near equal readings does not
  # chatter the valve.
  co2TieMargin = 20;

  co2Rooms = [
    { id = "floor0_living"; name = "floor0/living"; sensor = "sensor.floor0_living_switchbot_carbon_dioxide"; }
    { id = "floor0_bureau"; name = "floor0/bureau"; sensor = "sensor.floor0_bureau_switchbot_carbon_dioxide"; }
    { id = "floor1_fen";    name = "floor1/fen";    sensor = "sensor.floor1_fen_switchbot_carbon_dioxide"; }
  ];

  valve = "switch.floor0_living_wtw_valve_main";
  valveTarget = "binary_sensor.floor0_living_wtw_valve_main_target";
in
{

  services.home-assistant.config = {

    template = [
      {
        binary_sensor =
          (map
            (r: {
              name = "${r.name}/co2_high";
              unique_id = "${r.id}_co2_high";
              state = ''
                {% set co2 = states('${r.sensor}') | float(0) %}
                {% if co2 >= ${toString co2HighOn} %}
                  true
                {% elif co2 < ${toString co2HighOff} %}
                  false
                {% else %}
                  {{ is_state(this.entity_id, 'on') }}
                {% endif %}
              '';
            })
            co2Rooms)
          ++ [
            {
              # Opening this valve includes the living room in the WTW airflow;
              # closing it concentrates airflow on bureau and the bedrooms.
              #
              # Between 07:00 and 23:00, high CO2 overrides the occupancy
              # schedule (higher ppm wins when both zones are high). From 23:00
              # to 07:00 we stick to the regular schedule so lingering evening
              # CO2 in the living room does not starve the bedroom overnight.
              name = "floor0/living/wtw_valve/main_target";
              unique_id = "floor0_living_wtw_valve_main_target";
              state = ''
                {% set regular = is_state('input_boolean.floor0_living_in_use', 'on')
                     or is_state('binary_sensor.anyone_home', 'off') %}
                {% set night = now().hour >= 23 or now().hour < 7 %}
                {% set living_high = is_state('binary_sensor.floor0_living_co2_high', 'on') %}
                {% set bureau_high = is_state('binary_sensor.floor0_bureau_co2_high', 'on') %}
                {% set fen_high = is_state('binary_sensor.floor1_fen_co2_high', 'on') %}
                {% set other_high = bureau_high or fen_high %}
                {% if night %}
                  {{ regular }}
                {% elif living_high and other_high %}
                  {% set living_co2 = states('sensor.floor0_living_switchbot_carbon_dioxide') | float(0) %}
                  {% set other_co2 = [
                    states('sensor.floor0_bureau_switchbot_carbon_dioxide') | float(0) if bureau_high else 0,
                    states('sensor.floor1_fen_switchbot_carbon_dioxide') | float(0) if fen_high else 0
                  ] | max %}
                  {% if living_co2 - other_co2 > ${toString co2TieMargin} %}
                    true
                  {% elif other_co2 - living_co2 > ${toString co2TieMargin} %}
                    false
                  {% elif states(this.entity_id) in ['on', 'off'] %}
                    {{ is_state(this.entity_id, 'on') }}
                  {% else %}
                    {{ living_co2 >= other_co2 }}
                  {% endif %}
                {% elif living_high %}
                  true
                {% elif other_high %}
                  false
                {% else %}
                  {{ regular }}
                {% endif %}
              '';
            }
          ];
      }
    ];

    "automation manual" = [
      (ha.automation "floor0/living/wtw_valve" {
        mode = "restart";
        max_exceeded = "silent";
        triggers = [
          {
            platform = "state";
            entity_id = valveTarget;
            to = [ "on" "off" ];
          }
          {
            platform = "state";
            entity_id = valve;
            from = [ "unavailable" "unknown" ];
            to = [ "on" "off" ];
          }
          {
            platform = "homeassistant";
            event = "start";
          }
        ];
        actions = [
          (ha.action.conditional
            [ (ha.condition.template "{{ trigger.platform == 'homeassistant' }}") ]
            [
              {
                wait_template = "{{ states('${valve}') in ['on', 'off'] }}";
                timeout = "00:00:30";
                continue_on_timeout = true;
              }
            ]
            [ ]
          )
          (ha.action.conditional
            [
              (ha.condition.template ''
                {% set target = states('${valveTarget}') %}
                {{ target in ['on', 'off'] and not is_state('${valve}', target) }}
              '')
            ]
            [
              (ha.action.conditional
                [ (ha.condition.on valveTarget) ]
                [ (ha.action.on valve) ]
                [ (ha.action.off valve) ]
              )
            ]
            [ ]
          )
        ];
      })
    ];

  };
}