{ config, lib, pkgs, ha, ... }:
let

  # addr 2 = master US5000, addr 3 = expansion US3000C (see docs/solis-modbus.md
  # "Direct Pylontech vs Solis?"). Read-only diagnostics — sensor.system_house_pv_battery_soc
  # (Solis/CAN) stays the automation input, these feed a maintenance dashboard only.
  packs = [
    { addr = 2; label = "US5000"; }
    { addr = 3; label = "US3000C"; }
  ];

  # LFP voltage fans out on both knees: the upper knee (~90–100 % SoC, where
  # 147 mV collapsed to 1 mV once back on the plateau) and the lower knee
  # (≤ 15 % SoC, where winter low-battery rests regularly hit 40–55 mV on
  # US5000 while still > 3.11 V and ≤ 11 mV above 15 % SoC).
  # Page only when the spread is still there on the plateau (15–90 % SoC)
  # or a cell is emptying while SoC still says otherwise.
  cellImbalanceAlertMv = 40;
  cellImbalanceMinSoc = 15;
  cellImbalancePlateauSoc = 90;
  cellImbalanceFor = "00:15:00";
  cellLowVoltageV = 3.05;
  cellLowVoltageMinSoc = 15;
  cellLowVoltageFor = "00:15:00";
  maxTempAlertC = 45;
  maxTempFor = "00:10:00";

  # Pylontech's own guidance is a full absorb ~monthly for SoC calibration
  # and balancing. 45 d is the outer edge of that (a bit past 30 d) and is
  # OK here: 147 mV at the 90–100 % knee is not capacity loss, the plateau
  # / cell-low alerts catch a real weak cell, and summer still clips 98 %+
  # on big PV days.
  #
  # No `initial` on input_datetime.solar_battery_last_rebalance. HA applies
  # `initial` before restore and returns without reading the saved state
  # (input_datetime/__init__.py, "Priority 1: Initial value"), so every
  # restart — the 04:00 auto-upgrade included — rewrote the helper. A seed
  # of 2026-08-12 did exactly that: rebalance.record stamped 2026-09-25
  # 17:59 after a 4 h absorb, the 04:11 restart put 2026-08-12 back, and
  # the 18:00 overdue nag fired the next evening because that day was 45.
  # Same reason rebalance_absorb_accumulated_minutes has no `initial`.
  rebalanceMaxDaysDefault = 45;
  # CUMULATIVE hours at Solis SoC ≥ 98 % that count as an absorb window — the
  # tick no longer resets this to zero when SoC dips below 98 % (sunset,
  # a cloud), so a rebalance can legitimately span several days of partial
  # sun and still finish once the total adds up. Touching 99 % for ~2 h
  # (2026-08-26) was not enough for cell 12 in one sitting either way.
  # Manual grid fill: docs/battery-grid-charge-to-100.md.
  rebalanceAbsorbHours = 4;
  # Cells actually together *on* the knee: the gold-standard stamp.
  rebalanceCellsImbalanceMv = 30;
  rebalanceCellsMinV = 3.45;
  rebalanceCellsFor = "00:20:00";

  lastRebalanceEntity = "input_datetime.solar_battery_last_rebalance";
  rebalanceMaxDaysEntity = "input_number.solar_battery_rebalance_max_days";
  daysSinceEntity = "sensor.solar_battery_days_since_rebalance";
  overdueEntity = "binary_sensor.solar_battery_rebalance_overdue";
  solisSocEntity = "sensor.system_house_pv_battery_soc";

  rebalanceActiveEntity = "input_boolean.solar_battery_rebalance_active";
  # Live "currently at/above the knee" indicator — dashboard-only, no longer
  # drives the absorb math (that's rebalanceAbsorbAccumulatedEntity below).
  rebalanceAbsorbTimingEntity = "input_boolean.solar_battery_rebalance_absorb_timing";
  rebalanceRunStartEntity = "input_datetime.solar_battery_rebalance_run_start";
  # Cumulative minutes spent ≥ 98 % this run, one +5 tick at a time. Not
  # reset when SoC dips (unlike the old single "start" timestamp it
  # replaced) — only reset to 0 on a fresh run or when a run finishes/aborts.
  # No `initial` so it survives an HA restart mid-run, same trick as
  # input_number.car_charge_grid_target in tuya.nix.
  rebalanceAbsorbAccumulatedEntity = "input_number.solar_battery_rebalance_absorb_accumulated_minutes";
  rebalanceSnapshotEntity = "input_text.solar_battery_rebalance_snapshot";
  rebalanceUsingGridEntity = "input_boolean.solar_battery_rebalance_using_grid";
  rebalanceSolarEnoughEntity = "binary_sensor.solar_battery_rebalance_solar_enough";
  # TOU charge current is *battery* amps at ~50 V, not AC. 20 A ≈ 1.0 kW
  # grid, well under the 2.5 kW capaciteitstarief floor. Tick still
  # peak-caps so house load + this charge cannot stack over that floor.
  rebalanceChargeCurrentA = 20;
  rebalancePeakMarginKw = 0.2;
  rebalanceChargeCurrentTargetEntity = "sensor.solar_battery_rebalance_charge_current_target";
  # Was 16 h (same-day only). Now that absorb progress is cumulative, give a
  # run up to 4 days of patchy/partial sun before the grid fallback is
  # forced — see rebalanceGridFallbackHours below for how late that kicks in.
  rebalanceTimeoutHours = 96;
  # Grid fallback only arms once this few hours remain before the timeout —
  # i.e. a run gets (rebalanceTimeoutHours - this) of solar-only patience
  # first. Was armed immediately on the first insufficient-solar tick; that
  # made single-day-only mode the only real behavior even though the timer
  # itself could span days.
  rebalanceGridFallbackHours = 24;
  # US5000 4.8 kWh + US3000C 3.5 kWh (same 83 Wh/% as battery.nix).
  rebalancePackKwh = 8.3;
  rebalanceSolarMarginKwh = 1.5;
  solisWriteDelay = "00:00:15";

  storageModeEntity = "select.system_house_pv_storage_mode";
  allowGridEntity = "switch.system_house_pv_allow_grid_to_charge_the_battery";
  touChargeCurrentEntity = "number.system_house_pv_time_charging_charge_current";
  touDischargeCurrentEntity = "number.system_house_pv_time_charging_discharge_current";
  touChargeStartEntity = "time.system_house_pv_time_charging_charge_start_slot_1";
  touChargeEndEntity = "time.system_house_pv_time_charging_charge_end_slot_1";
  touDischargeStartEntity = "time.system_house_pv_time_charging_discharge_start_slot_1";
  touDischargeEndEntity = "time.system_house_pv_time_charging_discharge_end_slot_1";
  carChargerSwitch = "switch.system_car_charger";
  carChargerCurrentEntity = "number.system_car_charger_charging_current";
  # "Limited enabled" — charger is on but sitting at (or below) its lowest
  # ramp step, so blocking it for a rebalance costs ~nothing.
  carChargerLimitedCurrentA = 8;

  # Poll cycle is 5 min; go unavailable well past that (not on one missed
  # cycle) if pylontech2mqtt stops running, rather than silently freezing
  # on the last retained value forever.
  expireAfterSec = 1200;

  # MQTT discovery slugs the *name* ("State of Charge" → state_of_charge),
  # not the unique_id suffix ("soc"). Pass the live HA object_id here.
  entityId = pack: id: "sensor.pylontech_${lib.toLower pack.label}_pack_${toString pack.addr}_${id}";

  packAvailable = pack: ''
    states('${entityId pack "cell_imbalance"}') not in ['unknown', 'unavailable']
    and states('${entityId pack "state_of_charge"}') not in ['unknown', 'unavailable']
  '';

  plateauImbalanceTemplate = pack: ''
    {% set imb = states('${entityId pack "cell_imbalance"}') %}
    {% set soc = states('${entityId pack "state_of_charge"}') %}
    {{ ${packAvailable pack}
       and (soc | float(0)) > ${toString cellImbalanceMinSoc}
       and (soc | float(100)) < ${toString cellImbalancePlateauSoc}
       and (imb | float(0)) > ${toString cellImbalanceAlertMv} }}
  '';

  cellLowTemplate = pack: ''
    {% set vmin = states('${entityId pack "cell_min_voltage"}') %}
    {% set soc = states('${entityId pack "state_of_charge"}') %}
    {{ ${packAvailable pack}
       and states('${entityId pack "cell_min_voltage"}') not in ['unknown', 'unavailable']
       and (soc | float(0)) > ${toString cellLowVoltageMinSoc}
       and (vmin | float(4)) < ${toString cellLowVoltageV} }}
  '';

  cellsBalancedTemplate = ''
    {% set soc = states('${solisSocEntity}') | float(0) %}
    {% set imb2 = states('${entityId (builtins.elemAt packs 0) "cell_imbalance"}') %}
    {% set imb3 = states('${entityId (builtins.elemAt packs 1) "cell_imbalance"}') %}
    {% set vmin2 = states('${entityId (builtins.elemAt packs 0) "cell_min_voltage"}') %}
    {% set vmin3 = states('${entityId (builtins.elemAt packs 1) "cell_min_voltage"}') %}
    {{ soc >= 98
       and imb2 not in ['unknown', 'unavailable']
       and imb3 not in ['unknown', 'unavailable']
       and vmin2 not in ['unknown', 'unavailable']
       and vmin3 not in ['unknown', 'unavailable']
       and (imb2 | float(99)) < ${toString rebalanceCellsImbalanceMv}
       and (imb3 | float(99)) < ${toString rebalanceCellsImbalanceMv}
       and (vmin2 | float(0)) > ${toString rebalanceCellsMinV}
       and (vmin3 | float(0)) > ${toString rebalanceCellsMinV} }}
  '';

  lastRebalanceAsLocal = ''(states('${lastRebalanceEntity}') | as_datetime | as_local)'';

  packSlug = pack: "${lib.toLower pack.label}_pack_${toString pack.addr}";

  templateTrigger = id: template: for: {
    platform = "template";
    id = id;
    value_template = template;
    for = for;
  };

  packTemplateTrigger = pack: template: for:
    templateTrigger (packSlug pack) template for;

  packSensors = pack: let
    topic = "pylontech/pack_${toString pack.addr}/state";
    device = {
      identifiers = [ "pylontech_pack_${toString pack.addr}" ];
      name = "Pylontech ${pack.label} (pack ${toString pack.addr})";
      manufacturer = "Pylontech";
      model = pack.label;
    };
    entity = id: label: field: extra: {
      name = label;
      unique_id = ha.genId "pylontech_pack_${toString pack.addr}_${id}";
      state_topic = topic;
      value_template = "{{ value_json.${field} }}";
      entity_category = "diagnostic";
      state_class = "measurement";
      expire_after = expireAfterSec;
      device = device;
    } // extra;
  in [
    (entity "voltage" "Voltage" "voltage" { unit_of_measurement = "V"; device_class = "voltage"; })
    (entity "current" "Current" "current" { unit_of_measurement = "A"; device_class = "current"; })
    (entity "soc" "State of Charge" "soc_pct" { unit_of_measurement = "%"; device_class = "battery"; })
    (entity "remaining_capacity" "Remaining Capacity" "remaining_ah" { unit_of_measurement = "Ah"; })
    (entity "total_capacity" "Total Capacity" "total_ah" { unit_of_measurement = "Ah"; })
    (entity "cycles" "Cycles" "cycle" { state_class = "total_increasing"; })
    (entity "cell_min_voltage" "Cell Min Voltage" "cell_min_v" { unit_of_measurement = "V"; device_class = "voltage"; })
    (entity "cell_max_voltage" "Cell Max Voltage" "cell_max_v" { unit_of_measurement = "V"; device_class = "voltage"; })
    (entity "cell_imbalance" "Cell Imbalance" "cell_imbalance_mv" {
      unit_of_measurement = "mV";
      json_attributes_topic = topic;
      json_attributes_template = "{{ {'cell_voltages': value_json.cell_voltages} | tojson }}";
    })
    (entity "avg_temperature" "Avg Temperature" "avg_temp" { unit_of_measurement = "°C"; device_class = "temperature"; })
    (entity "min_temperature" "Min Temperature" "min_temp" { unit_of_measurement = "°C"; device_class = "temperature"; })
    (entity "max_temperature" "Max Temperature" "max_temp" { unit_of_measurement = "°C"; device_class = "temperature"; })
  ];

  systemAlarmTopic = "pylontech/system/alarm";
  systemAlarmEntityId = "binary_sensor.pylontech_system_alarm";

  stampLastRebalance = {
    service = "input_datetime.set_datetime";
    target.entity_id = lastRebalanceEntity;
    data.datetime = "{{ now().strftime('%Y-%m-%d %H:%M:%S') }}";
  };

  stampDatetime = entity: {
    service = "input_datetime.set_datetime";
    target.entity_id = entity;
    data.datetime = "{{ now().strftime('%Y-%m-%d %H:%M:%S') }}";
  };

  setTime = entity: time: {
    service = "time.set_value";
    target.entity_id = entity;
    data.time = time;
  };

  snapshotJson = ''
    {{ {
      "m": states('${storageModeEntity}'),
      "g": states('${allowGridEntity}'),
      "ca": states('${touChargeCurrentEntity}'),
      "da": states('${touDischargeCurrentEntity}'),
      "cs": states('${touChargeStartEntity}'),
      "ce": states('${touChargeEndEntity}'),
      "ds": states('${touDischargeStartEntity}'),
      "de": states('${touDischargeEndEntity}')
    } | to_json }}
  '';

  # Expression (no {{ }}) — snapshot is always written before restore.
  snap = field: default: "(states('${rebalanceSnapshotEntity}') | from_json).${field} | default('${default}')";

  asLocal = entity: ''(states('${entity}') | as_datetime | as_local)'';

  runTimedOut = ''
    {% set start = ${asLocal rebalanceRunStartEntity} %}
    {{ start is not none
       and (now() - start).total_seconds() >= ${toString (rebalanceTimeoutHours * 3600)} }}
  '';

  runNearTimeout = ''
    {% set start = ${asLocal rebalanceRunStartEntity} %}
    {{ start is not none
       and (now() - start).total_seconds() >= ${toString ((rebalanceTimeoutHours - rebalanceGridFallbackHours) * 3600)} }}
  '';

  restoreAllowGrid = ha.action.conditional
    [ (ha.condition.template "{{ ${snap "g" "off"} == 'on' }}") ]
    [ (ha.action.on allowGridEntity) ]
    [ (ha.action.off allowGridEntity) ];

  armGridActions = [
    (ha.action.on rebalanceUsingGridEntity)
    (ha.action.on allowGridEntity)
    (ha.action.delay solisWriteDelay)
    (ha.action.set_value storageModeEntity "Self-Use + TOU")
    (ha.action.delay solisWriteDelay)
    (ha.action.set_value touDischargeCurrentEntity 0)
    (ha.action.delay solisWriteDelay)
    (setTime touDischargeStartEntity "00:00:00")
    (ha.action.delay solisWriteDelay)
    (setTime touDischargeEndEntity "00:00:00")
    (ha.action.delay solisWriteDelay)
    (setTime touChargeStartEntity "{{ now().strftime('%H:%M:00') }}")
    (ha.action.delay solisWriteDelay)
    (setTime touChargeEndEntity "23:59:00")
    (ha.action.delay solisWriteDelay)
    (ha.action.set_value touChargeCurrentEntity "{{ states('${rebalanceChargeCurrentTargetEntity}') | int(${toString rebalanceChargeCurrentA}) }}")
  ];

  restoreSolisActions = [
    (ha.action.set_value touChargeCurrentEntity 0)
    (ha.action.delay solisWriteDelay)
    (setTime touChargeStartEntity "{{ ${snap "cs" "00:00:00"} }}")
    (ha.action.delay solisWriteDelay)
    (setTime touChargeEndEntity "{{ ${snap "ce" "00:00:00"} }}")
    (ha.action.delay solisWriteDelay)
    (setTime touDischargeStartEntity "{{ ${snap "ds" "00:00:00"} }}")
    (ha.action.delay solisWriteDelay)
    (setTime touDischargeEndEntity "{{ ${snap "de" "00:00:00"} }}")
    (ha.action.delay solisWriteDelay)
    (ha.action.set_value touDischargeCurrentEntity "{{ ${snap "da" "0"} }}")
    (ha.action.delay solisWriteDelay)
    (ha.action.set_value storageModeEntity "{{ ${snap "m" "Self-Use"} }}")
    (ha.action.delay solisWriteDelay)
    restoreAllowGrid
    (ha.action.delay solisWriteDelay)
    (ha.action.set_value touChargeCurrentEntity "{{ ${snap "ca" "0"} }}")
    (ha.action.delay solisWriteDelay)
  ];

  restoreActions = message: [
    (ha.action.conditional
      [ (ha.condition.on rebalanceUsingGridEntity) ]
      restoreSolisActions
      [ ]
    )
    (ha.action.off rebalanceAbsorbTimingEntity)
    (ha.action.set_value rebalanceAbsorbAccumulatedEntity 0)
    (ha.action.off rebalanceUsingGridEntity)
    (ha.action.off rebalanceActiveEntity)
    (ha.action.notify "Battery rebalance" message)
  ];

in
{
  services.home-assistant.config = {
    mqtt.sensor = lib.concatMap packSensors packs;

    mqtt.binary_sensor = [
      {
        name = "Alarm";
        unique_id = ha.genId "pylontech_system_alarm";
        state_topic = systemAlarmTopic;
        value_template = "{{ 'ON' if value_json.problem else 'OFF' }}";
        payload_on = "ON";
        payload_off = "OFF";
        device_class = "problem";
        entity_category = "diagnostic";
        expire_after = expireAfterSec;
        json_attributes_topic = systemAlarmTopic;
        json_attributes_template = "{{ value_json | tojson }}";
        device = {
          identifiers = [ "pylontech_system" ];
          name = "Pylontech System";
          manufacturer = "Pylontech";
        };
      }
    ];

    input_datetime = {
      solar_battery_last_rebalance = {
        name = "solar/battery/last_rebalance";
        has_date = true;
        has_time = true;
        # No initial — see the comment on rebalanceMaxDaysDefault. A value
        # here is reapplied on every HA start and discards the stamp.
        icon = "mdi:battery-sync";
      };
      solar_battery_rebalance_run_start = {
        name = "solar/battery/rebalance_run_start";
        has_date = true;
        has_time = true;
        icon = "mdi:timer-play";
      };
    };

    input_boolean = {
      solar_battery_rebalance_active = {
        name = "solar/battery/rebalance_active";
        icon = "mdi:battery-sync";
      };
      solar_battery_rebalance_absorb_timing = {
        name = "solar/battery/rebalance_absorb_timing";
        icon = "mdi:timer-outline";
      };
      solar_battery_rebalance_using_grid = {
        name = "solar/battery/rebalance_using_grid";
        icon = "mdi:transmission-tower";
      };
    };

    input_text = {
      solar_battery_rebalance_snapshot = {
        name = "solar/battery/rebalance_snapshot";
        max = 255;
        icon = "mdi:content-save";
      };
    };

    input_number = {
      solar_battery_rebalance_max_days = {
        name = "solar/battery/rebalance_max_days";
        min = 14;
        max = 90;
        step = 1;
        initial = rebalanceMaxDaysDefault;
        mode = "box";
        unit_of_measurement = "d";
        icon = "mdi:calendar-clock";
      };
      solar_battery_rebalance_absorb_accumulated_minutes = {
        name = "solar/battery/rebalance_absorb_accumulated_minutes";
        min = 0;
        max = rebalanceAbsorbHours * 60 * 4;
        step = 5;
        mode = "box";
        unit_of_measurement = "min";
        icon = "mdi:timer-plus";
      };
    };

    template = [
      {
        sensor = [
          {
            name = "solar/battery/days_since_rebalance";
            unique_id = ha.genId "solar/battery/days_since_rebalance";
            unit_of_measurement = "d";
            icon = "mdi:calendar-clock";
            state_class = "measurement";
            state = ''
              {% set last = ${lastRebalanceAsLocal} %}
              {% if last %}
                {{ ((now() - last).total_seconds() / 86400) | int }}
              {% endif %}
            '';
            availability = "{{ ${lastRebalanceAsLocal} is not none }}";
          }
          {
            name = "solar/battery/rebalance_absorb_remaining";
            unique_id = ha.genId "solar/battery/rebalance_absorb_remaining";
            unit_of_measurement = "min";
            icon = "mdi:timer-sand";
            state_class = "measurement";
            state = ''
              {% if not is_state('${rebalanceActiveEntity}', 'on') %}
                0
              {% else %}
                {% set left = ${toString (rebalanceAbsorbHours * 60)} - (states('${rebalanceAbsorbAccumulatedEntity}') | float(0)) %}
                {{ [0, left] | max | round(0) | int }}
              {% endif %}
            '';
          }
          {
            name = "solar/battery/rebalance_charge_current_target";
            unique_id = ha.genId "solar/battery/rebalance_charge_current_target";
            unit_of_measurement = "A";
            device_class = "current";
            state_class = "measurement";
            icon = "mdi:current-dc";
            state = ''
              {# Battery-side amps. 20 A × ~50 V ≈ 1 kW, not 20 A × 230 V. #}
              {% set cap = (states('sensor.electricity_capacity_cap') | float(2.5)) %}
              {% set import_w = states('sensor.electricity_grid_consumed_power_mean_1m') | float(states('sensor.electricity_grid_consumed_power') | float(0)) %}
              {% set batt_w = states('sensor.electricity_battery_power') | float(0) %}
              {% set batt_charge_kw = [0, -batt_w / 1000] | max %}
              {% set other_kw = (import_w / 1000) - batt_charge_kw %}
              {% set pack_v = states('sensor.system_house_pv_battery_voltage_bms') | float(50) %}
              {% set pack_v = pack_v if pack_v >= 40 else 50 %}
              {% set headroom_kw = cap - ${toString rebalancePeakMarginKw} - other_kw %}
              {% set amps = (headroom_kw * 1000 / pack_v) | round(0) | int %}
              {{ [[amps, 0] | max, ${toString rebalanceChargeCurrentA}] | min }}
            '';
          }
        ];
        binary_sensor = [
          {
            name = "solar/battery/rebalance_solar_enough";
            unique_id = ha.genId "solar/battery/rebalance_solar_enough";
            icon = "mdi:solar-power";
            state = ''
              {% set soc = states('${solisSocEntity}') | float(0) %}
              {% set to_full = (100 - soc) / 100 * ${toString rebalancePackKwh} %}
              {% set remaining = states('sensor.solar_forecast_today_remaining') | float(states('sensor.energy_production_today_remaining') | float(0)) %}
              {{ soc >= 98 or remaining > (to_full + ${toString rebalanceSolarMarginKwh}) }}
            '';
          }
          {
            name = "solar/battery/rebalance_overdue";
            unique_id = ha.genId "solar/battery/rebalance_overdue";
            device_class = "problem";
            icon = "mdi:battery-alert";
            state = ''
              {% set days = states('${daysSinceEntity}') | float(0) %}
              {% set max_days = states('${rebalanceMaxDaysEntity}') | float(${toString rebalanceMaxDaysDefault}) %}
              {{ days >= max_days }}
            '';
            availability = "{{ states('${daysSinceEntity}') not in ['unknown', 'unavailable'] }}";
          }
        ];
      }
    ];

    "automation manual" = [
      (ha.automation "solar/battery/pylontech/alert.cell_imbalance" {
        triggers = map (pack: packTemplateTrigger pack (plateauImbalanceTemplate pack) cellImbalanceFor) packs;
        actions = [
          (ha.action.notify
            "Battery cell imbalance (off the knee)"
            ''{{ trigger.id }} is {{ states('sensor.pylontech_' + trigger.id + '_cell_imbalance') }} mV at {{ states('sensor.pylontech_' + trigger.id + '_state_of_charge') }}% SoC (threshold ${toString cellImbalanceAlertMv} mV between ${toString cellImbalanceMinSoc}–${toString cellImbalancePlateauSoc}%). Min cell {{ states('sensor.pylontech_' + trigger.id + '_cell_min_voltage') }} V — spread on the plateau, not the normal LFP knees. Check cell_voltages.''
          )
        ];
        mode = "queued";
      })
      (ha.automation "solar/battery/pylontech/alert.cell_low" {
        triggers = map (pack: packTemplateTrigger pack (cellLowTemplate pack) cellLowVoltageFor) packs;
        actions = [
          (ha.action.notify
            "Battery cell emptying early"
            ''{{ trigger.id }} min cell {{ states('sensor.pylontech_' + trigger.id + '_cell_min_voltage') }} V while pack SoC is still {{ states('sensor.pylontech_' + trigger.id + '_state_of_charge') }}% (alert below ${toString cellLowVoltageV} V above ${toString cellLowVoltageMinSoc}%). Weak cell is cutting usable capacity.''
          )
        ];
        mode = "queued";
      })
      (ha.automation "solar/battery/pylontech/alert.high_temperature" {
        triggers = map (pack: ha.trigger.above_for (entityId pack "max_temperature") maxTempAlertC maxTempFor) packs;
        actions = [
          (ha.action.notify
            "Battery pack overheating"
            ''{{ trigger.to_state.attributes.friendly_name }} is {{ trigger.to_state.state }} °C (threshold ${toString maxTempAlertC} °C).''
          )
        ];
        mode = "queued";
      })
      (ha.automation "solar/battery/pylontech/alert.system_alarm" {
        triggers = [ (ha.trigger.on systemAlarmEntityId) ];
        actions = [
          (ha.action.notify
            "Battery BMS alarm"
            ''Pylontech BMS reports: {{ trigger.to_state.attributes.active_alarms | join(', ') }}''
          )
        ];
        mode = "queued";
      })
      (ha.automation "solar/battery/pylontech/rebalance.record" {
        triggers = [
          ((ha.trigger.above_for solisSocEntity 97 "${lib.fixedWidthNumber 2 rebalanceAbsorbHours}:00:00") // { id = "absorb"; })
          (templateTrigger "cells" cellsBalancedTemplate rebalanceCellsFor)
        ];
        conditions = [
          (ha.condition.template ''
            {% set last = ${lastRebalanceAsLocal} %}
            {{ last is none or (now() - last).total_seconds() > 86400 }}
          '')
        ];
        actions = [
          stampLastRebalance
          (ha.action.notify
            "Battery rebalance recorded"
            ''{% if trigger.id == 'cells' %}Cells together on the knee (both packs < ${toString rebalanceCellsImbalanceMv} mV above ${toString rebalanceCellsMinV} V).{% else %}Solis SoC stayed ≥ 98% for ${toString rebalanceAbsorbHours} h.{% endif %} Next reminder in {{ states('${rebalanceMaxDaysEntity}') | int(${toString rebalanceMaxDaysDefault}) }} days.''
          )
        ];
        mode = "single";
      })
      (ha.automation "solar/battery/pylontech/rebalance.overdue" {
        triggers = [ (ha.trigger.at "18:00:00") ];
        conditions = [ (ha.condition.on overdueEntity) ];
        actions = [
          (ha.action.notify
            "Battery rebalance overdue"
            ''Last full absorb was {{ states('${daysSinceEntity}') }} days ago ({{ states('${lastRebalanceEntity}') }}). Trigger Rebalance pack: a sunny afternoon only blocks the car and waits for PV; if remaining solar cannot finish the pack (typical winter) it grid-charges at ~1 kW under the peak cap.''
          )
        ];
        mode = "single";
      })
      (ha.automation "solar/battery/pylontech/rebalance.auto_trigger" {
        # Overdue + near-full-on-solar + the car isn't going to miss the current: fire
        # rebalance.run itself instead of waiting on the 18:00 nag. rebalance.run already
        # no-ops if a run is already active, but the overdue/active conditions here keep
        # this from re-triggering every 5 min once one starts.
        triggers = [
          (ha.trigger.above_for solisSocEntity 98 "00:05:00")
          (ha.trigger.off carChargerSwitch)
          (ha.trigger.below carChargerCurrentEntity (carChargerLimitedCurrentA + 1))
        ];
        conditions = [
          (ha.condition.off rebalanceActiveEntity)
          (ha.condition.on overdueEntity)
          (ha.condition.above solisSocEntity 97)
          (ha.condition.template ''
            {% set charger_off = is_state('${carChargerSwitch}', 'off') %}
            {% set charger_limited = is_state('${carChargerSwitch}', 'on')
               and (states('${carChargerCurrentEntity}') | int(99)) <= ${toString carChargerLimitedCurrentA} %}
            {{ charger_off or charger_limited }}
          '')
        ];
        actions = [ (ha.action.automation "solar_battery_pylontech_rebalance_run") ];
        mode = "single";
      })
      (ha.automation "solar/battery/pylontech/rebalance.run" {
        triggers = [ ];
        actions = [
          (ha.action.conditional
            [ (ha.condition.on rebalanceActiveEntity) ]
            [
              (ha.action.notify
                "Battery rebalance"
                "Already running since {{ states('${rebalanceRunStartEntity}') }}. Trigger automation.solar_battery_pylontech_rebalance_cancel to abort and restore."
              )
            ]
            [
              (ha.action.conditional
                [ (ha.condition.template cellsBalancedTemplate) ]
                [
                  stampLastRebalance
                  (ha.action.notify
                    "Battery rebalance skipped"
                    ''Cells already balanced at ≥ 98 % SoC (both packs < ${toString rebalanceCellsImbalanceMv} mV, min cell > ${toString rebalanceCellsMinV} V) — recorded as done, no car block or grid charge needed.''
                  )
                ]
                [
                  (ha.action.set_value rebalanceSnapshotEntity snapshotJson)
                  (stampDatetime rebalanceRunStartEntity)
                  (ha.action.set_value rebalanceAbsorbAccumulatedEntity 0)
                  (ha.action.conditional
                    [ (ha.condition.above solisSocEntity 97) ]
                    [ (ha.action.on rebalanceAbsorbTimingEntity) ]
                    [ (ha.action.off rebalanceAbsorbTimingEntity) ]
                  )
                  (ha.action.off rebalanceUsingGridEntity)
                  (ha.action.on rebalanceActiveEntity)
                  (ha.action.delay "00:00:05")
                  (ha.action.off_retry carChargerSwitch { })
                  (ha.action.conditional
                    [ (ha.condition.on rebalanceSolarEnoughEntity) ]
                    [
                      (ha.action.notify
                        "Battery rebalance started (solar)"
                        ''Enough PV left to finish the pack ({{ states('sensor.solar_forecast_today_remaining') | float(states('sensor.energy_production_today_remaining') | float(0)) | round(1) }} kWh remaining). Car blocked while at/near the top; no grid charge yet. Can span several days on patchy sun — grid only kicks in ${toString rebalanceGridFallbackHours} h before the ${toString rebalanceTimeoutHours} h timeout if solar still hasn't finished it. Cancel: automation.solar_battery_pylontech_rebalance_cancel.''
                      )
                    ]
                    (
                      armGridActions ++ [
                        (ha.action.notify
                          "Battery rebalance started (grid)"
                          ''Not enough PV left today to finish the pack — grid TOU {{ states('${rebalanceChargeCurrentTargetEntity}') | int(${toString rebalanceChargeCurrentA}) }} A (max ${toString rebalanceChargeCurrentA} A ≈ 1 kW, peak-capped). Car blocked. Restores after ${toString rebalanceAbsorbHours} h cumulative at ≥ 98 %. Cancel: automation.solar_battery_pylontech_rebalance_cancel.''
                        )
                      ]
                    )
                  )
                ]
              )
            ]
          )
        ];
        mode = "single";
      })
      (ha.automation "solar/battery/pylontech/rebalance.cancel" {
        triggers = [ ];
        conditions = [ (ha.condition.on rebalanceActiveEntity) ];
        actions = restoreActions "Cancelled — Solis setpoints restored, car charging unblocked.";
        mode = "single";
      })
      (ha.automation "solar/battery/pylontech/rebalance.tick" {
        triggers = [
          (ha.trigger.time_pattern_minutes "/5")
          {
            platform = "homeassistant";
            event = "start";
          }
        ];
        conditions = [ (ha.condition.on rebalanceActiveEntity) ];
        actions = [
          (ha.action.conditional
            [ (ha.condition.on rebalanceUsingGridEntity)
              (ha.condition.template ''
                {% set t = states('${rebalanceChargeCurrentTargetEntity}') | int(-1) %}
                {% set c = states('${touChargeCurrentEntity}') | float(-1) | round(0) | int %}
                {{ t >= 0 and t != c }}
              '') ]
            [ (ha.action.set_value touChargeCurrentEntity "{{ states('${rebalanceChargeCurrentTargetEntity}') | int(0) }}") ]
            [ ]
          )
          # Cumulative absorb tick — bump the accumulator whenever currently at/above
          # the knee, and reflect that live in the timing indicator. Unlike the old
          # single-start-timestamp design, a dip below 97 % (sunset, a cloud) just
          # pauses this — it does not lose progress already banked.
          (ha.action.conditional
            [ (ha.condition.above solisSocEntity 97) ]
            [
              (ha.action.on rebalanceAbsorbTimingEntity)
              (ha.action.set_value rebalanceAbsorbAccumulatedEntity
                "{{ min(${toString (rebalanceAbsorbHours * 60)}, (states('${rebalanceAbsorbAccumulatedEntity}') | float(0)) + 5) }}")
            ]
            [ (ha.action.off rebalanceAbsorbTimingEntity) ]
          )
          {
            choose = [
              {
                conditions = [ (ha.condition.template runTimedOut) ];
                sequence = restoreActions "Timed out after ${toString rebalanceTimeoutHours} h without ${toString rebalanceAbsorbHours} h cumulative at ≥ 98 %. Solis setpoints restored.";
              }
              {
                conditions = [ (ha.condition.above rebalanceAbsorbAccumulatedEntity ((rebalanceAbsorbHours * 60) - 1)) ];
                sequence = [
                  stampLastRebalance
                ] ++ restoreActions "Absorb complete (${toString rebalanceAbsorbHours} h cumulative at ≥ 98 %, possibly across multiple sessions). Solis setpoints restored, car charging unblocked.";
              }
              {
                conditions = [
                  (ha.condition.off rebalanceUsingGridEntity)
                  (ha.condition.off rebalanceSolarEnoughEntity)
                  (ha.condition.below solisSocEntity 98)
                  (ha.condition.template runNearTimeout)
                ];
                sequence = armGridActions ++ [
                  (ha.action.notify
                    "Battery rebalance → grid"
                    ''Solar hasn't finished the pack after several days — switching to grid TOU {{ states('${rebalanceChargeCurrentTargetEntity}') | int(${toString rebalanceChargeCurrentA}) }} A (capped under the 15-min peak) with ${toString rebalanceGridFallbackHours} h left before timeout.''
                  )
                ];
              }
            ];
            default = [
              (ha.action.conditional
                [ (ha.condition.on rebalanceUsingGridEntity)
                  (ha.condition.template ''
                    {% set start = states('${touChargeStartEntity}') %}
                    {% set end = states('${touChargeEndEntity}') %}
                    {% set now_t = now().strftime('%H:%M:%S') %}
                    {{ start in ['unknown', 'unavailable']
                       or end in ['unknown', 'unavailable']
                       or now_t < start or now_t > end }}
                  '') ]
                [
                  (setTime touChargeStartEntity "{{ now().strftime('%H:%M:00') }}")
                  (ha.action.delay solisWriteDelay)
                  (setTime touChargeEndEntity "23:59:00")
                ]
                [ ]
              )
            ];
          }
        ];
        mode = "single";
        max_exceeded = "silent";
      })
    ];
  };
}
