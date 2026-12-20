{ config, lib, pkgs, ha, ... }:
let
  # Declaratively expose every light_plug and light_switch as a HA `light.*`
  # entity backed by its Z2M `switch.*` entity (avoiding Z2M's deprecated
  # switch->light discovery override). Single-gang devices drop the old `_l1`
  # suffix; multi-gang switches keep `_l1`/`_l2` via `endpoints`.
  switchLights =
    let
      devices = builtins.filter (d: !(d.nativeLight or false)) (
        (import ../devices/light_plug.nix) ++ (import ../devices/light_switch.nix)
      );
      mkLight = d: ep:
        let
          baseName = "${d.floor}/${d.zone}/${d.type}/${d.name}";
          name = if ep == null then baseName else "${baseName}/${ep}";
          switchId = "switch.${ha.genId name}";
        in
        {
          inherit name;
          unique_id = ha.genId name;
          state = "{{ is_state('${switchId}', 'on') }}";
          availability = "{{ states('${switchId}') not in ['unknown', 'unavailable'] }}";
          turn_on = [ (ha.action.on switchId) ];
          turn_off = [ (ha.action.off switchId) ];
        };
    in
    lib.concatMap (d: map (mkLight d) (d.endpoints or [ null ])) devices;
in
{
  services.home-assistant.config = {
    template = [
      {
        light = switchLights;
      }
    ];

    "automation manual" = [ ]
      ++
      (ha.automationOnOff "kerstverlichting"
        {
          triggersOn = [
            {
              platform = "sun";
              event = "sunset";
              offset = "-00:30:00";
            }
            (ha.trigger.at "07:00:00")
          ];
          triggersOff = [
            (ha.trigger.at "23:00:00")
            {
              platform = "sun";
              event = "sunrise";
              offset = "00:30:00";
            }
          ];
          entities = [ "light.garden_voordeur_light_plug_cirkel" ];
        })
      ++
      (ha.automationOnOff "floor0/living/light/kerstboom"
        {
          triggersOn = [
            (ha.trigger.on "binary_sensor.floor0_living_active")
            { platform = "homeassistant"; event = "start"; }
            {
              platform = "state";
              entity_id = "light.floor0_living_light_plug_kerstboom";
              from = "unavailable";
            }
          ];
          conditionsOn = [
            (ha.condition.on "binary_sensor.floor0_living_active")
          ];
          triggersOff = [
            (ha.trigger.off "binary_sensor.floor0_living_active")
            { platform = "homeassistant"; event = "start"; }
            {
              platform = "state";
              entity_id = "light.floor0_living_light_plug_kerstboom";
              from = "unavailable";
            }
          ];
          conditionsOff = [
            (ha.condition.off "binary_sensor.floor0_living_active")
          ];
          entities = [ "light.floor0_living_light_plug_kerstboom" ];
        })
      ++
      (ha.automationOnOff "floor0/living/lights"
        {
          triggersOn = [
            {
              platform = "sun";
              event = "sunset";
              offset = "-00:30:00";
            }
            (ha.trigger.on "input_boolean.floor0_living_in_use")
            (ha.trigger.on "binary_sensor.weather_low_light")
          ];
          conditionsOn = [
            {
              condition = "or";
              conditions = [
                # Existing evening rule: always turn on at sunset-30m (even when
                # living_in_use is off between 18:00 and 22:00 with the TV off).
                {
                  condition = "and";
                  conditions = [
                    {
                      condition = "sun";
                      after = "sunset";
                      after_offset = "-00:30:00";
                    }
                    {
                      condition = "time";
                      before = "22:00:00";
                    }
                  ];
                }
                # Low-light rule: turn on whenever the living room is in use and
                # it is dark outside (rooftop PV low-light or sun dark window).
                {
                  condition = "and";
                  conditions = [
                    (ha.condition.on "input_boolean.floor0_living_in_use")
                    {
                      condition = "or";
                      conditions = [
                        (ha.condition.on "binary_sensor.weather_low_light")
                        {
                          condition = "sun";
                          after = "sunset";
                          after_offset = "-00:30:00";
                          before = "sunrise";
                          before_offset = "00:30:00";
                        }
                      ];
                    }
                  ];
                }
              ];
            }
          ];
          triggersOff = [
            (ha.trigger.at "23:59:00")
            (ha.trigger.off_for "input_boolean.floor0_living_in_use" "00:04:00")
            (ha.trigger.off "binary_sensor.weather_low_light")
            {
              platform = "sun";
              event = "sunrise";
              offset = "00:30:00";
            }
          ];
          conditionsOff = [
            {
              condition = "or";
              conditions = [
                (ha.condition.time_after "22:00:00")
                {
                  condition = "and";
                  conditions = [
                    (ha.condition.off "input_boolean.floor0_living_in_use")
                    {
                      condition = "sun";
                      before = "sunset";
                      before_offset = "-00:30:00";
                    }
                  ];
                }
                {
                  condition = "and";
                  conditions = [
                    (ha.condition.off "binary_sensor.weather_low_light")
                    {
                      condition = "sun";
                      after = "sunrise";
                      after_offset = "00:30:00";
                      before = "sunset";
                      before_offset = "-00:30:00";
                    }
                  ];
                }
              ];
            }
          ];
          entities = [ "light.floor0_living_light_kattenlamp" "light.floor0_living_light_bollamp" "light.floor0_living_light_booglamp" ];
        })
      ++
      (ha.automationOnOff "floor0/bureau/lights"
        {
          triggersOn = [
            (ha.trigger.on "input_boolean.floor0_bureau_in_use")
            (ha.trigger.on "binary_sensor.weather_low_light")
            {
              platform = "sun";
              event = "sunset";
              offset = "-00:30:00";
            }
          ];
          conditionsOn = [
            (ha.condition.on "input_boolean.floor0_bureau_in_use")
            {
              condition = "or";
              conditions = [
                (ha.condition.on "binary_sensor.weather_low_light")
                {
                  condition = "sun";
                  after = "sunset";
                  after_offset = "-00:30:00";
                  before = "sunrise";
                  before_offset = "00:30:00";
                }
              ];
            }
          ];
          triggersOff = [
            {
              platform = "sun";
              event = "sunrise";
              offset = "00:30:00";
            }
            (ha.trigger.off "binary_sensor.weather_low_light")
            (ha.trigger.off "input_boolean.floor0_bureau_in_use")
          ];
          conditionsOff = [
            {
              condition = "or";
              conditions = [
                (ha.condition.off "input_boolean.floor0_bureau_in_use")
                {
                  condition = "and";
                  conditions = [
                    (ha.condition.off "binary_sensor.weather_low_light")
                    {
                      condition = "sun";
                      after = "sunrise";
                      after_offset = "00:30:00";
                      before = "sunset";
                      before_offset = "-00:30:00";
                    }
                  ];
                }
              ];
            }
          ];
          entities = [ "light.floor0_bureau_light_desk" ];
        })
      ++
      (ha.automationOnOff "floor0/keuken/light/aanrecht" {
        triggersOn = [ (ha.trigger.on "light.floor0_keuken_light_switch_main_l2") ];
        triggersOff = [ (ha.trigger.off "light.floor0_keuken_light_switch_main_l2") ];
        entities = [ "light.floor0_keuken_light_plug_aanrecht" ];
      })
      ++
      (ha.automationOnOff "floor1/badkamer/light/spiegel" {
        triggersOn = [ (ha.trigger.on "light.floor1_badkamer_light_switch_main_l2") ];
        triggersOff = [ (ha.trigger.off "light.floor1_badkamer_light_switch_main_l2") ];
        entities = [ "light.floor1_badkamer_light_switch_spiegel" ];
      })
    ;

    recorder.exclude = {
      entities = [
      ];
      entity_globs = [
        "automation.*_turn_on"
        "automation.*_turn_off"
      ];
    };

  };
}
