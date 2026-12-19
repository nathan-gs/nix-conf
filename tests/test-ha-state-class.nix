# Validates that every Home Assistant sensor defined in Nix config (`template`,
# `mqtt.sensor`, `rest`) has a valid `state_class` (so Long-Term Statistics are
# recorded and don't silently drop off after the 10-day `states` cleanup), and
# that `state_class` is compatible with `device_class`.
#
# Non-numeric (string/enum) sensors without a `device_class` must be listed
# explicitly in `nonNumericSensors` below so new numeric sensors can never
# accidentally ship without a `state_class`.
{ lib, haConfig }:

let
  validStateClasses = [ "measurement" "measurement_angle" "total" "total_increasing" ];

  # Device classes that are inherently non-numeric and cannot have a state_class.
  nonNumericDeviceClasses = [ "timestamp" "date" "enum" ];

  # String/categorical sensors with no device_class that intentionally have no
  # state_class (keyed by unique_id, falling back to name).
  nonNumericSensors = [
    "car_audi_a6_source"
    "heating_decision"
    "itho_wtw_actual_mode"
    "system_car_charger_override_mode"
    "wtw_target_fan"
  ];

  templateSensors =
    lib.concatMap (block: map (s: s // { _source = "template"; }) (block.sensor or [ ]))
      (haConfig.template or [ ]);

  mqttSensors =
    map (s: s // { _source = "mqtt.sensor"; }) (haConfig.mqtt.sensor or [ ]);

  restSensors =
    lib.concatMap (block: map (s: s // { _source = "rest"; }) (block.sensor or [ ]))
      (haConfig.rest or [ ]);

  allSensors = templateSensors ++ mqttSensors ++ restSensors;

  sensorKey = s: s.unique_id or s.name or "<unnamed>";

  checkSensor = s:
    let
      key = sensorKey s;
      sc = s.state_class or null;
      dc = s.device_class or null;
      src = s._source;
    in
    if sc == null then
      if (dc != null && lib.elem dc nonNumericDeviceClasses)
        # HA forbids `state_class: measurement` on `device_class: monetary`
        # (only `total` is allowed), so daily fixed-rate monetary sensors
        # intentionally omit state_class.
        || dc == "monetary"
        || lib.elem key nonNumericSensors
      then
        [ ]
      else
        [ "${src}: ${key} is missing state_class (set state_class or add to nonNumericSensors in tests/test-ha-state-class.nix)" ]
    else
      lib.optional (!(lib.elem sc validStateClasses))
        "${src}: ${key} has invalid state_class '${sc}'"
      ++ lib.optional (dc != null && lib.elem dc nonNumericDeviceClasses)
        "${src}: ${key} has non-numeric device_class '${dc}' with state_class '${sc}'"
      ++ lib.optional (dc == "energy" && sc == "measurement")
        "${src}: ${key} has device_class 'energy' with state_class 'measurement' (HA rejects this; use 'total'/'total_increasing' or device_class 'energy_storage')"
      ++ lib.optional (dc == "monetary" && sc != "total")
        "${src}: ${key} has device_class 'monetary' with state_class '${sc}' (HA only allows 'total' or unset)";

  sensorErrors = lib.concatMap checkSensor allSensors;

  presentWithoutStateClass =
    map sensorKey (builtins.filter (s: (s.state_class or null) == null) allSensors);

  staleAllowlist =
    lib.filter (k: !(lib.elem k presentWithoutStateClass)) nonNumericSensors;

  staleErrors = map
    (k: "stale nonNumericSensors entry '${k}' in tests/test-ha-state-class.nix (sensor removed or now has state_class)")
    staleAllowlist;

  errors = sensorErrors ++ staleErrors;
in
if errors == [ ] then
  "ok (${toString (builtins.length allSensors)} HA sensors checked for state_class)"
else
  throw ("HA state_class check failed:\n  - " + lib.concatStringsSep "\n  - " errors)
