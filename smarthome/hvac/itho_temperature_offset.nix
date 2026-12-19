{ config, lib, pkgs, ha, ... }:

# Keeps the Itho HRU 350's temperature setpoints honest despite its intake
# NTC reading ~2-3 °C warm (measured 2026-11: +2.2 °C mean against
# sensor.outdoor_temperature, ~+2.9 °C near freezing; the room NTC is within
# 0.5 °C and needs nothing). The unit has no sensor-offset setting and the
# add-on cannot inject a temperature, so instead the setpoints that are
# compared against that NTC are shifted by the tracked offset:
#
#   itho reading = true temperature - offset   (offset = outdoor - raw, < 0)
#   setpoint     = wanted true temperature - offset
#
# The offset grows as it gets colder, and much faster than a 7-day average
# follows: on 2026-11-22 the week's average was -2.4 °C while the live
# offset near 0 °C was -4.2 to -4.6 °C. With the frost setpoint shifted by
# the average, the Itho read 4.1 °C against a 4.0 °C pre-heater line while
# the air was at 0 °C, and the heater never started. So each setpoint is
# shifted by the offset learned where it matters:
#
#   frost  : the mean offset over hours with outdoor below coldBelow, kept
#            for 30 days so it survives a mild spell between frosts
#   summer : the plain 7-day average, which in summer is learned at summer
#            temperatures
#
# Writes go through the add-on's REST API, which only accepts indexes listed
# under System > "Activate settings indexes". 1 and 10 must be in that list;
# a rejected write just leaves the readback sensor showing the old value.

let
  host = "http://wtw-itho.l.nathan.gs";

  # Outdoor temperature below which the offset counts towards the frost
  # setpoint. The correction sensor (ventilation.nix) only learns above
  # 0.5 °C, to keep the pre-heater's warmth out of it, so this is the
  # 0.5..1.5 °C band, just above frost and next to the heater's 1.0 °C
  # outdoor guard (electric_heating.nix). It has to be this narrow: the
  # offset changes ~1 °C per °C outside. Measured 2026-11-22..24, the NTC
  # read 2.9 °C warm at 1.5..3 °C outside, 4.3 at 0.5..1.5 and 5.0 at -1.
  # A 3 °C band let a mild afternoon drag the offset from -4.87 to -3.57,
  # and the frost setting to 3.0, so the heater only started at -1 °C real.
  coldBelow = 1.5;
  # What the 0.5..1.5 band measured, for a fresh install with no history.
  coldSeed = -4.3;

  # Itho setting index -> the true temperature it should trigger at.
  setpoints = [
    {
      index = 1;
      key = "frost_temperature";
      offset = "sensor.itho_wtw_inlet_temperature_offset_cold";
      # Where the Itho's own frost protection (which slows the supply fan)
      # kicks in. Kept low on purpose: the pre-heater is the first line of
      # defence and the Itho's slowdown only a backstop for nights the
      # heater cannot cover. -0.5 is what the factory 3.5 °C setting really
      # meant with the NTC's ~4 °C cold bias. The pre-heater starts at a
      # true ≤ 0.5 °C on the inlet air-quality sensor (electric_heating.nix),
      # and, running, lifts the air several °C (500 W at ~175 m³/h is ~8 °C),
      # so the Itho should only need to slow on a hard frost.
      # Keep the two in step when changing either.
      want = -0.5;
      step = 0.5; # "type": "float" on the unit
      min = 0;
      max = 7;
    }
    {
      index = 10;
      key = "summer_temperature";
      offset = "sensor.itho_wtw_inlet_temperature_offset";
      want = 19.0;
      step = 1; # "type": "int" on the unit: send whole degrees only
      min = 15;
      max = 25;
    }
  ];
in
{
  services.home-assistant.config = {

    sensor = [
      {
        # Time-weighted, so the many updates during a fast-changing hour
        # do not outweigh a long steady night.
        platform = "statistics";
        name = "itho_wtw_inlet_temperature_offset";
        unique_id = "itho_wtw_inlet_temperature_offset";
        entity_id = "sensor.itho_wtw_inlet_temperature_correction";
        state_characteristic = "average_step";
        max_age.days = 7;
        sampling_size = 20000;
        keep_last_sample = true;
        precision = 2;
      }
      {
        # Mean over samples, not time: the cold-hours input below holds its
        # value outside the cold band, and a held value adds no samples, so
        # only offsets actually measured in the band count. The statistics
        # are rebuilt from the input's recorder history on every start, so
        # samples from a wrong band only leave by ageing out (30 days) or by
        # recorder.purge_entities on the input sensor before a restart.
        platform = "statistics";
        name = "itho_wtw_inlet_temperature_offset_cold";
        unique_id = "itho_wtw_inlet_temperature_offset_cold";
        entity_id = "sensor.itho_wtw_inlet_temperature_correction_cold";
        state_characteristic = "mean";
        max_age.days = 30;
        sampling_size = 20000;
        keep_last_sample = true;
        precision = 2;
      }
    ];

    template = [
      {
        sensor = [
          (ha.sensor.temperature "itho_wtw_inlet_temperature_correction_cold" ''
            {% set c = states('sensor.itho_wtw_inlet_temperature_correction') | float(none) %}
            {% set outdoor = states('sensor.outdoor_temperature') | float(none) %}
            {% set prev = states('sensor.itho_wtw_inlet_temperature_correction_cold') | float(none) %}
            {# After a restart prev is unknown: hold the learned mean instead,
               so a restart adds no new information to it; coldSeed only on a
               fresh install. #}
            {% set learned = states('sensor.itho_wtw_inlet_temperature_offset_cold') | float(none) %}
            {# Below 0.5 the correction is held, possibly at a value learned
               somewhere milder: taking it would add a sample from outside
               the band. #}
            {% if c is not none and outdoor is not none and 0.5 <= outdoor < ${toString coldBelow} %}
              {{ c }}
            {% elif prev is not none %}
              {{ prev }}
            {% elif learned is not none %}
              {{ learned }}
            {% else %}
              {{ ${toString coldSeed} }}
            {% endif %}
          '')
        ];
      }
    ];

    rest = map (s: {
      resource = "${host}/api/v2/settings?index=${toString s.index}";
      scan_interval = 3600;
      sensor = [
        {
          name = "itho_wtw_setting_${s.key}";
          unique_id = "itho_wtw_setting_${s.key}";
          value_template = "{{ value_json.data.current }}";
          unit_of_measurement = "°C";
          device_class = "temperature";
          state_class = "measurement";
          icon = "mdi:thermometer-lines";
        }
      ];
    }) setpoints;

    rest_command.itho_wtw_setting = {
      url = "${host}/api/v2/settings";
      method = "put";
      content_type = "application/json";
      payload = ''{"index": {{ index }}, "value": {{ value }}}'';
    };

    "automation manual" = [
      (ha.automation "itho_wtw/temperature_setpoints" {
        triggers = [
          (ha.trigger.at "03:30:00")
          {
            trigger = "homeassistant";
            event = "start";
          }
        ];
        actions = [
          # Let the rest sensors poll once after a restart.
          { delay.minutes = 2; }
          {
            repeat.for_each = map (s: {
              inherit (s) index key offset want step min max;
            }) setpoints;
            repeat.sequence = [
              {
                variables = {
                  offset = "{{ states(repeat.item.offset) | float(none) }}";
                  # Rounded to the setting's own step: no finer than the
                  # NTC can be trusted, and it keeps EEPROM writes rare.
                  # An int setting gets a bare integer ("21", not "21.0").
                  target = ''
                    {% set s = repeat.item.step %}
                    {% set t = ((repeat.item.want - (offset if offset is not none else 0)) / s) | round(0) * s %}
                    {% set t = [repeat.item.max, [repeat.item.min, t] | max] | min %}
                    {{ t | int if s >= 1 else t }}
                  '';
                  current = "{{ states('sensor.itho_wtw_setting_' ~ repeat.item.key) | float(none) }}";
                };
              }
              {
                "if" = [
                  # Sanity band: a broken outdoor sensor must not drag the
                  # setpoints around. Measured offsets are -1 to -5.
                  (ha.condition.template ''{{ offset is not none and -7 < offset < 1 }}'')
                  (ha.condition.template ''{{ current is none or (target | float - current) | abs >= repeat.item.step }}'')
                ];
                "then" = [
                  {
                    service = "rest_command.itho_wtw_setting";
                    data = {
                      index = "{{ repeat.item.index }}";
                      value = "{{ target }}";
                    };
                  }
                  {
                    service = "homeassistant.update_entity";
                    target.entity_id = "{{ 'sensor.itho_wtw_setting_' ~ repeat.item.key }}";
                  }
                ];
              }
            ];
          }
        ];
      })
    ];
  };
}
