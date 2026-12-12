{ lib }:

let
  ha = import ../lib/ha.nix { inherit lib; };

  assertEq = name: expected: actual:
    if expected == actual then
      { inherit name; ok = true; }
    else
      throw "FAIL ${name}:\n  expected: ${builtins.toJSON expected}\n  actual:   ${builtins.toJSON actual}";

  assertTrue = name: cond:
    if cond then
      { inherit name; ok = true; }
    else
      throw "FAIL ${name}: condition was false";

  avgSensor = ha.sensor.avg_from_list "living/temp" [
    "states('sensor.a')"
    "states('sensor.b')"
    "states('sensor.c')"
  ] {
    unit_of_measurement = "°C";
    device_class = "temperature";
    adjustments = [ 1.0 (-2.0) 0.5 ];
  };

  onOff = ha.automationOnOff "lights/hall" {
    triggersOn = [ (ha.trigger.on "binary_sensor.motion") ];
    triggersOff = [ (ha.trigger.off_for "binary_sensor.motion" "00:05:00") ];
    entities = [ "light.hall" "switch.accent" ];
  };

  tests = [
    (assertEq "genId normalizes slashes, dots, spaces, case"
      "electricity_demand_management_ev_charger"
      (ha.genId "Electricity/Demand.Management EV/Charger"))

    (assertEq "sensor.temperature unique_id and unit"
      { unique_id = "room_temp"; unit = "°C"; dc = "temperature"; }
      (let s = ha.sensor.temperature "Room/Temp" "{{ 21 }}"; in {
        unique_id = s.unique_id;
        unit = s.unit_of_measurement;
        dc = s.device_class;
      }))

    (assertEq "action.set_value uses select_option for select entities"
      { service = "select.select_option"; option = "eco"; }
      (let a = ha.action.set_value "select.mode" "eco"; in {
        service = a.service;
        option = a.data.option;
      }))

    (assertEq "action.set_value uses select_option for input_select entities"
      { service = "input_select.select_option"; option = "home"; }
      (let a = ha.action.set_value "input_select.preset" "home"; in {
        service = a.service;
        option = a.data.option;
      }))

    (assertEq "action.set_value uses set_value for number entities"
      { service = "number.set_value"; value = 16; }
      (let a = ha.action.set_value "number.amps" 16; in {
        service = a.service;
        value = a.data.value;
      }))

    (assertEq "automationOnOff builds turn_on and turn_off with domain-specific services"
      [
        { id = "lights_hall_turn_on"; services = [ "light.turn_on" "switch.turn_on" ]; }
        { id = "lights_hall_turn_off"; services = [ "light.turn_off" "switch.turn_off" ]; }
      ]
      (map (a: { id = a.id; services = map (act: act.service) a.action; }) onOff))

    (assertEq "action.off_retry guards with condition.on and attempt limit"
      { cond = "state"; entity = "switch.charger"; attempts = "{{ repeat.index <= 4 }}"; }
      (let r = ha.action.off_retry "switch.charger" { attempts = 4; timeout = "00:00:30"; }; in {
        cond = (builtins.elemAt r.repeat."while" 0).condition;
        entity = (builtins.elemAt r.repeat."while" 0).entity_id;
        attempts = (builtins.elemAt r.repeat."while" 1).value_template;
      }))

    (assertEq "utility_meter keys by name_cycle"
      { grid_daily = { source = "sensor.grid"; cycle = "daily"; }; }
      (ha.utility_meter "grid" "sensor.grid" "daily"))

    (assertEq "utility_meters generates base + multiple cycles"
      {
        grid = { source = "sensor.grid"; };
        grid_daily = { source = "sensor.grid"; cycle = "daily"; };
        grid_monthly = { source = "sensor.grid"; cycle = "monthly"; };
      }
      (ha.utility_meters "grid" "sensor.grid" [ null "daily" "monthly" ]))

    (assertEq "availability joins is_number checks"
      "{{ states('sensor.a') | is_number and states('sensor.b') | is_number }}"
      (ha.availability [ "sensor.a" "sensor.b" ]))

    (assertEq "condition.is_number builds template condition"
      { condition = "template"; value_template = "{{ states('sensor.x') | is_number }}"; }
      (ha.condition.is_number "sensor.x"))

    (assertEq "action.notify targets notify_nathan with continue_on_error"
      { service = "notify.mobile_app_nphone_p10pro"; continue_on_error = true; }
      (let a = ha.action.notify "t" "m"; in {
        inherit (a) service continue_on_error;
      }))

    (assertEq "action.notify_all expands notify_all in parallel with continue_on_error"
      [
        { service = "notify.mobile_app_nphone_p10pro"; continue_on_error = true; }
        { service = "notify.mobile_app_fphone"; continue_on_error = true; }
      ]
      (map (a: { inherit (a) service continue_on_error; }) (ha.action.notify_all "t" "m").parallel))

    # Regression check for avg_from_list index-mismatch bug:
    # Must iterate over `values | length` (not `valid_values | length`) so each
    # sensor keeps its own adjustment index when an earlier sensor is unavailable.
    (assertTrue "avg_from_list iterates over values (not valid_values) to preserve adjustment indices"
      (lib.hasInfix "range(values | length)" avgSensor.state))
  ];
in
  assert (builtins.all (t: t.ok) tests);
  "ok (${toString (builtins.length tests)} ha.nix tests passed)"
