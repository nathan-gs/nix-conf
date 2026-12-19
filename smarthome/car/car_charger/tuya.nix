{ ha, ... }:

{

  services.home-assistant.config = {

    input_boolean = {
      # Set by the 21:00 "plan tomorrow" automation from the solar forecast, so the
      # actionable notification's "Home" reply knows whether to grid-charge to 60% (sunny,
      # solar tops up) or 70% (dull day). See car_charger.plan_tomorrow below.
      car_charge_sunny_tomorrow = {
        name = "car/charge_sunny_tomorrow";
        icon = "mdi:weather-sunny";
      };
      # Set by the morning battery boost automation (re-evaluated every 15 min from 05:00 to
      # 07:00) when the solar forecast is >= 9 kWh and the home battery holds meaningfully
      # more than input_number.car_charge_boost_floor. Charging runs until the battery reaches
      # that floor (gated in should_charge below), then car_charger.morning_battery_boost_done
      # clears this flag. Also cleared at 09:00 and reset nightly at 21:00 by plan_tomorrow, so
      # a battery that solar refills past the floor cannot silently re-arm the boost during
      # peak hours.
      car_charge_morning_boost = {
        name = "car/charge_morning_boost";
        icon = "mdi:battery-arrow-up";
      };
    };

    input_number = {
      # Overnight grid-charge ceiling (%). The offpeak charger fills to this SoC from the
      # grid; solar tops up the rest during the day. Default 70, or 75 when tomorrow's solar
      # forecast is under 12 kWh; the plan_tomorrow flow drops it to 50 to stay home or
      # raises it to 100 for a long drive, and resets it to that default each evening
      # before re-asking.
      # No `initial` so the value restores across HA restarts (a nightly "long drive" 100%
      # survives a 3am restart mid-charge). On the very first boot it comes up at `min`, so
      # min is 50 — the lowest intended target — not something that would starve the charge.
      car_charge_grid_target = {
        name = "car/charge_grid_target";
        icon = "mdi:battery-charging-70";
        min = 40;
        max = 100;
        step = 5;
        unit_of_measurement = "%";
        mode = "slider";
      };

      # Dynamic stop floor (%) for the morning battery boost, recomputed every 15 min from
      # 05:00 by car_charger.morning_battery_boost. It is the SoC the pack must keep back to
      # carry the house on its own until solar out-produces the baseload — the point of the
      # boost is to move stored energy into the car, not to hand the house over to the grid at
      # 07:00. Written by the automation, read by should_charge and by
      # morning_battery_boost_done; never set by hand.
      car_charge_boost_floor = {
        name = "car/charge_boost_floor";
        icon = "mdi:battery-lock";
        min = 10;
        max = 60;
        step = 1;
        unit_of_measurement = "%";
        mode = "box";
      };
    };

    input_select = {
      car_charge_override = {
        name = "car/charge_override";
        icon = "mdi:car-electric";
        options = [ "auto" "auto + battery" "on" "battery drain" "solar+grid boost" "solar+grid 16a" "off" ];
      };
      system_car_charger_current_override_a = {
        name = "system/car_charger/current_override_a";
        icon = "mdi:current-ac";
        options = [ "auto" "6"  "8" "10" "13" "16" ]; 
      };
    };


    # 3-minute time-weighted mean of solar_surplus, which target_current sizes the solar charge
    # current from. Instantaneous surplus jumps for ~10s after every current step (the car's
    # power moves at once, the DSMR reading lags), which would bounce the target between steps;
    # in steady state the car's own draw cancels out of it, so the mean is stable at any current.
    sensor = [
      {
        platform = "statistics";
        name = "system/car_charger/solar_surplus_mean_3m";
        unique_id = "system_car_charger_solar_surplus_mean_3m";
        entity_id = "sensor.system_car_charger_solar_surplus";
        state_characteristic = "average_step";
        max_age.minutes = 3;
        sampling_size = 200;
        keep_last_sample = true;
      }
    ];

    template = [
      {
        sensor = [
          {
            # Power (W) the house leaves for the car: what the car could draw with the grid at 0.
            # car + export - import - battery (battery + is discharging): a discharging house
            # battery never counts, a charging one does, since the hybrid inverter gives up
            # battery charge before it imports. Same formula as solar_charge_eligible.
            name = "system/car_charger/solar_surplus";
            unique_id = "system_car_charger_solar_surplus";
            unit_of_measurement = "W";
            device_class = "power";
            state_class = "measurement";
            icon = "mdi:solar-power";
            state = ''
              {% set import_w = states('sensor.electricity_grid_consumed_power') | float(0) %}
              {% set export_w = states('sensor.electricity_grid_returned_power') | float(0) %}
              {% set battery_w = states('sensor.electricity_battery_power') | float(0) %}
              {% set car_w = states('sensor.car_charger_power') | float(0) %}
              {{ (car_w + export_w - import_w - battery_w) | round(0) }}
            '';
          }
          {
            # SoC the charge gates actually read. Source is car/audi-a6/battery
            # (smarthome/car/audi-a6.nix), which picks the fresher of Audi Connect
            # and the EU Data Act portal by car-captured timestamp and keeps the
            # last value in between snapshots. While that entity is
            # unavailable, `float(100)` would read as "already full" and
            # should_charge_offpeak would never start. After the unknown flag has
            # held (see audi_soc_unknown), report 50%. That is above the 35%
            # emergency floor, so a missing reading does not grid-charge through the
            # peak. Off-peak charging runs while car_charge_grid_target is above 50
            # (the 70 and 100 plans). The car stops at the target set in the myAudi
            # app. A live reading is passed through unchanged. Age of a held reading
            # is not a fault: a parked car often has nothing newer than the last
            # snapshot, and that SoC is still the right one.
            name = "system/car_charger/audi_soc";
            unique_id = "system_car_charger_audi_soc";
            unit_of_measurement = "%";
            device_class = "battery";
            state_class = "measurement";
            icon = "mdi:battery-unknown";
            state = ''
              {% set raw = states('sensor.car_audi_a6_battery') %}
              {% if is_state('binary_sensor.system_car_charger_audi_soc_unknown', 'on') %}
                {{ 50 }}
              {% else %}
                {{ raw | float(100) }}
              {% endif %}
            '';
            attributes = {
              assumed = "{{ is_state('binary_sensor.system_car_charger_audi_soc_unknown', 'on') }}";
            };
          }
          {
            # Single source of truth for what each input_select.car_charge_override entry
            # actually does. force_on / boost / cap are the ONLY things that vary by mode —
            # everything else (low_soc, should_charge_offpeak, solar_eligible, morning_boost,
            # rebalance, capacity_pause in should_charge; headroom/solar-throttle in
            # target_current) applies the same regardless of mode.
            #
            #   mode               force charge on    boost (skip solar throttle)   cap
            #   auto               no                 only if offpeak+sunny+below   13A
            #                                          target (auto_boost, below)
            #   auto + battery     no                 no (solar throttle itself     13A
            #                                          reserves 500W for the house
            #                                          battery — see target_current)
            #   on                 yes                no                            13A
            #   battery drain      while soc > 20%     while soc > 20%              13A
            #   solar+grid boost   yes                yes                           13A
            #   solar+grid 16a     yes                yes                           16A
            #   off                no                 no                            13A (moot —
            #                                                                       should_charge
            #                                                                       is forced off)
            name = "system/car_charger/override_mode";
            unique_id = "system_car_charger_override_mode";
            icon = "mdi:car-electric";
            state = "{{ states('input_select.car_charge_override') }}";
            attributes = {
              force_on = ''
                {% set override = states('input_select.car_charge_override') %}
                {% set battery = states('sensor.system_house_pv_battery_soc') | int(0) %}
                {{ override in ['on', 'solar+grid boost', 'solar+grid 16a']
                   or (override == 'battery drain' and battery > 20) }}
              '';
              boost = ''
                {% set override = states('input_select.car_charge_override') %}
                {% set battery = states('sensor.system_house_pv_battery_soc') | int(0) %}
                {# "sunny" here is real-time solar output (solar_boost, solar > 1000 W), not the
                   forecast-based car_charge_sunny_tomorrow, which is set the evening before for
                   the next day's plan — the wrong signal for a live "is it sunny now" check. #}
                {% set offpeak = is_state('binary_sensor.electricity_is_offpeak', 'on') %}
                {% set sunny = is_state('binary_sensor.system_car_charger_solar_boost', 'on') %}
                {% set soc = states('sensor.system_car_charger_audi_soc') | float(100) %}
                {% set target = states('input_number.car_charge_grid_target') | float(70) %}
                {{ override in ['solar+grid boost', 'solar+grid 16a']
                   or (override == 'battery drain' and battery > 20)
                   or (override == 'auto' and offpeak and sunny and soc < target) }}
              '';
              cap = "{{ 16 if states('input_select.car_charge_override') == 'solar+grid 16a' else 13 }}";
            };
          }
          {
            # The current cap (A) for this charge mode, before headroom/peak-shaving scale it
            # down further. Split out of target_current so the "what mode am I in" decision is
            # readable on its own, separate from the "how much headroom is there right now" math.
            name = "system/car_charger/current_cap";
            unique_id = "system_car_charger_current_cap";
            unit_of_measurement = "A";
            device_class = "current";
            state_class = "measurement";
            icon = "mdi:current-ac";
            state = ''
              {% set cap = state_attr('sensor.system_car_charger_override_mode', 'cap') | int(13) %}
              {# The manual current override is a MAX, not a fixed value — headroom/peak-shaving
                 in target_current can still scale the actual current down under it. A hard fixed
                 value ignored the capacity tariff and grid headroom entirely, which let the
                 charger sit at a current the house couldn't sustain. #}
              {% set override = states('input_select.system_car_charger_current_override_a') | int(0) %}
              {% if override > 0 %}
                {% set cap = min(cap, override) %}
              {% endif %}
              {{ cap }}
            '';
          }
          {
            # How much current (A) the capaciteitstarief 15-min-average cap allows right now,
            # ignoring solar-throttle and mode cap. 0 means not even 6A fits under the peak — see
            # binary_sensor.system_car_charger_capacity_pause. Simulated in
            # docs/ev-battery-peak-coordination.md.
            name = "system/car_charger/capacity_headroom_current";
            unique_id = "system_car_charger_capacity_headroom_current";
            unit_of_measurement = "A";
            device_class = "current";
            state_class = "measurement";
            icon = "mdi:transmission-tower-import";
            state = ''
              {# One rule for the whole quarter. The car may run `allowed` for the next 2 minutes
                 (about how long set_current takes to react) and then 8A to the end of the quarter,
                 such that the quarter's average lands on target. So it front-loads (10A) and
                 finishes on 8A; 6A only if 8A would breach the peak (the car's fixed ~250W overhead
                 makes 6A the least efficient step), 0 if even 6A would.
                 Peak = sensor.electricity_capacity_cap (max of 2.5 kW, 3.5 kW Nov-Feb, and this month's peak). Target sits 0.1 kW under it,
                 where the house battery starts peak-shaving (overdischargesoc_target in
                 solar/battery.nix), so the car never makes the battery cover it. #}
              {% set peak_kw = (states('sensor.electricity_capacity_cap') | float(2.5)) %}
              {% set target_kw = peak_kw - 0.1 %}
              {% set left = (15 - now().minute % 15) * 60 - now().second %}
              {# power_15m still shows the previous quarter for ~10s after it rolls over. #}
              {% set banked = states('sensor.electricity_delivery_power_15m') | float(0) if left < 870 else 0 %}
              {# Instantaneous, not the 1-min mean: car_charger_power steps instantly, a mean lags it
                 and the mismatch made the simulated car oscillate down to 6A on every step. #}
              {% set grid_kw = states('sensor.electricity_grid_consumed_power') | float(0) / 1000 %}
              {% set car_kw = states('sensor.car_charger_power') | int(0) / 1000 %}
              {# Not floored at 0: negative means solar and/or the house battery already cover that
                 much of the car, so the grid has room for more. Floored, the step-limit below became
                 a fixed ceiling of (target + 0.5) / 230 = 12A (→ the 10A step) every daytime quarter
                 at the 2.5 kW floor, even with grid import at 0 — 'solar+grid boost' (13A) sat at
                 10A on 2026-11-26 while the battery fed the car at 82%. The battery still stops
                 at its own floor; then grid import rises, house_kw turns positive and this
                 throttles as before (docs/ev-battery-peak-coordination.md). #}
              {% set house_kw = grid_kw - car_kw %}
              {% set a8_kw = 8 * 230 / 1000 %}
              {% set a6_kw = 6 * 230 / 1000 %}
              {% set h = [left, 120] | min %}
              {% set allowed_kw = ((target_kw - banked) * 900 - (house_kw + a8_kw) * (left - h)) / [h, 60] | max - house_kw %}
              {# At most ~one step above the steady rate, or it sprints to 13A at the start of every
                 quarter and spends the rest stepping back down. Except at night while the house
                 battery is above 20%: it then tops up each quarter (night_car_floor in
                 solar/battery.nix), and the car should use that at 13A. #}
              {% set battery_phase = (now().hour >= 22 or now().hour < 7) and states('sensor.system_house_pv_battery_soc') | int(0) > 20 %}
              {% set allowed_kw = [allowed_kw, target_kw - house_kw + (0.9 if battery_phase else 0.5)] | min %}
              {% set a = (allowed_kw * 1000 / 230) | round(0, 'floor') | int %}
              {% if a >= 8 %}
                {% set out = a %}
              {% elif banked + (house_kw + a8_kw) * left / 900 <= peak_kw %}
                {% set out = 8 %}
              {% elif banked + (house_kw + a6_kw) * left / 900 <= peak_kw %}
                {% set out = 6 %}
              {% else %}
                {% set out = 0 %}
              {% endif %}
              {# Don't let a measurement race pause the car. house_kw = grid - car mixes two sensors
                 that move at different times: when the car steps its current, car_charger_power
                 follows at once but the DSMR reading lags up to ~10s, so for that moment house_kw
                 is off by the whole step and even 6A looks like a breach; the quarter rollover
                 does the same for a few seconds. capacity_pause has no delay_on, so one such
                 sample stopped the car (2026-11-23/24: all 20 overnight stops; 70 of 92 pauses
                 14-24 Nov recovered within 20s). So a 0 inside those two windows keeps the
                 previous value; a real overload still pauses once the window has passed (≤20s at
                 ≤8A adds ≤0.04 kW to that quarter), and every 0 outside them pauses at once.
                 See docs/ev-battery-peak-coordination.md. #}
              {% set since_step = (now() - states.number.system_car_charger_charging_current.last_changed).total_seconds()
                   if states.number.system_car_charger_charging_current is not none else 999 %}
              {% set racing = since_step < 20 or left > 880 %}
              {% set previous = this.state | int(0) if this is defined and this.state is not none else 0 %}
              {{ previous if (out == 0 and racing and previous > 0) else out }}
            '';
          }
          {
            name = "system/car_charger/target_current";
            unique_id = "system_car_charger_target_current";
            unit_of_measurement = "A";
            device_class = "current";
            state_class = "measurement";
            icon = "mdi:current-ac";
            state = ''
              {# Start from the capacity-tariff headroom (capacity_headroom_current),
                 throttle to available solar unless boosting, then clamp to this mode's cap and
                 quantize down to a step the charger accepts (steps[0] = 6A is always the floor —
                 select() below returns nothing below it, so `or [steps[0]]` catches that). #}
              {% set steps = [6, 8, 10, 13, 16] %}
              {% set battery_mode = states('input_select.car_charge_override') == 'auto + battery' %}
              {% set boost = is_state('binary_sensor.system_car_charger_boost_active', 'on') %}
              {% set cap = states('sensor.system_car_charger_current_cap') | int(13) %}
              {% set target_a = states('sensor.system_car_charger_capacity_headroom_current') | int(6) %}
              {% if is_state('binary_sensor.system_car_charger_solar_boost', 'on') and not boost %}
                {# Size to the surplus the house leaves for the car (solar_surplus_mean_3m, the same
                   car + export - import - battery that solar_charge_eligible judges), rounded
                   down. It used to be round(gross PV / 230): the house's own load was never
                   subtracted and it rounded up, so on 2026-11-24 (WTW heater on, 2.0-2.2 kW PV)
                   the car ran 8-10A and imported 0.6-1 kW, ~37% of its charge from the grid at
                   peak rate. Still clamped by the capacity headroom.
                   auto + battery reserves 500W for the home battery and caps at 8A; every other
                   mode caps at 16A and, when the battery's comfortably charged (50-80%) with
                   plenty of solar still to come today, gets a floor bump to 13A regardless of the
                   surplus. #}
                {% set surplus = states('sensor.system_car_charger_solar_surplus_mean_3m') | float(0) %}
                {% set reserve_w = 500 if battery_mode else 0 %}
                {% set solar_cap = 8 if battery_mode else 16 %}
                {% set solar_a = [0, ((surplus - reserve_w) / 230) | round(0, 'floor') | int] | max %}
                {% set target_a = min(target_a, solar_cap, solar_a) %}
                {% set battery = states('sensor.system_house_pv_battery_soc') | int(0) %}
                {% set remaining_energy = states('sensor.solar_forecast_today_remaining') | float(states('sensor.energy_production_today_remaining') | float(0)) %}
                {% if not battery_mode and battery > 50 and battery <= 80 and remaining_energy > 5 %}
                  {% set target_a = 13 %}
                {% endif %}
              {% endif %}
              {% set target_a = min(target_a, cap) %}
              {{ (steps | select('le', target_a) | list or [steps[0]]) | max }}
            '';
          }
        ];
        binary_sensor = [
          {
            # car/audi-a6/battery unavailable (both Audi Connect and the EU Data Act
            # portal down) long enough that the last reading cannot be trusted. The
            # sources lag while the entity stays available, so this does not look at
            # age_minutes. delay_on
            # ignores the unavailable blip after an HA restart, when the integration
            # has not polled yet; a real outage (hours) still trips. delay_off hands
            # control back to the live SoC as soon as the sensor returns.
            name = "system/car_charger/audi_soc_unknown";
            unique_id = "system_car_charger_audi_soc_unknown";
            icon = "mdi:cloud-off-outline";
            state = ''
              {{ states('sensor.car_audi_a6_battery') in ['unknown', 'unavailable', 'none'] }}
            '';
            delay_on = "00:10:00";
            delay_off = "00:02:00";
          }
          {
            # Pause charging (should_charge off) when
            #  - even 6A would push this quarter over the peak (headroom 0), or
            #  - the house battery is peak-shaving (floor < 15%) and discharging: the inverter
            #    feeds whatever load is on, so a throttled car still drains it — only stopping the
            #    car keeps the reserve for the house (2026-10-10 22:00: 14% -> 7% in 12 min).
            # Charging off the battery down to the 20% car floor is fine and not paused.
            # Resumes once clear for 2 minutes straight (delay_off), so a load that keeps running
            # holds the car off instead of restarting it every quarter. 2 min, not 5: the pause only
            # trips on a real breach, and simulation (cycling WTW heater + late 2 kW jumps) showed no
            # flapping or extra peaks at 2 min, +0.3-0.7 kWh a night, ~1 extra stop.
            name = "system/car_charger/capacity_pause";
            unique_id = "system_car_charger_capacity_pause";
            icon = "mdi:transmission-tower-off";
            state = ''
              {% set no_room = states('sensor.system_car_charger_capacity_headroom_current') | int(6) == 0 %}
              {% set peak_shaving = states('number.system_house_pv_overdischarge_soc') | int(20) < 15 %}
              {% set discharging = states('sensor.electricity_battery_power') | float(0) > 100 %}
              {{ no_room or (peak_shaving and discharging) }}
            '';
            delay_off = "00:02:00";
          }
          {
            # Peak-hour emergency floor: charge only when SoC is critically low.
            # Offpeak uses should_charge_offpeak + car_charge_grid_target (50/70/100).
            name = "system/car_charger/low_soc";
            unique_id = "system_car_charger_low_soc";
            icon = "mdi:battery-low";
            state = ''
              {% set soc = states('sensor.system_car_charger_audi_soc') | float(100) %}
              {{ soc < 35 }}
            '';
          }
          {
            name = "system/car_charger/should_charge_offpeak";
            unique_id = "system_car_charger_should_charge_offpeak";
            icon = "mdi:clock-outline";
            state = ''
              {% set soc = states('sensor.system_car_charger_audi_soc') | float(100) %}
              {% set offpeak = is_state('binary_sensor.electricity_is_offpeak', 'on') %}
              {# Grid-charge ceiling is set the evening before via the plan_tomorrow flow
                 (60 sunny / 70 default / 100 long drive); falls back to 70. #}
              {% set target = states('input_number.car_charge_grid_target') | float(70) %}
              {# On the solar-first plan (sunny + home, target 60) grid only guarantees the
                 floor OVERNIGHT — the daytime belongs to solar. This matters on weekends,
                 where offpeak runs all day and would otherwise let the grid pre-empt the sun.
                 Weekdays are unaffected (daytime is peak, so offpeak is already false). For
                 higher targets (dull / drive) there is no solar to protect, so daytime
                 offpeak grid charging stays enabled. #}
              {% set solar_first = target <= 60 %}
              {% set daytime = is_state('sun.sun', 'above_horizon') %}
              {# Sunny (real-time solar, not last night's forecast) + low tariff + below target:
                 solar+grid boost (see target_current) takes over instead of ceding daytime to
                 solar-only, so the solar_first carve-out shouldn't block grid charging here. #}
              {% set sunny = is_state('binary_sensor.system_car_charger_solar_boost', 'on') %}
              {{ offpeak and soc < target and not (solar_first and daytime and not sunny) }}
            '';
          }
          {
            name = "system/car_charger/solar_charge_eligible";
            unique_id = "system_car_charger_solar_charge_eligible";
            icon = "mdi:solar-power";
            # "At the 6 A minimum, would the car import less than 0.4 kW?" — judged on the
            # surplus the house leaves for the car, with the car's own load added back so that
            # starting it cannot knock out its own eligibility.
            #
            # History (2026-11-14):
            # - This used to read electricity_delivery_power_15m_estimated, which includes the
            #   car: a 2.3 kW car on 2.3 kW of sun pushed it past 0.4 within a minute of every
            #   start, ~40 start/stop cycles in a day.
            # - The first fix, max(0, grid - car) < 0.4, only asked "is the house self-sufficient
            #   without the car" and never "is there enough surplus *for* the car": at 14:35 it
            #   kept the car at 6 A (1.38 kW) on a 0.18 kW surplus, 1.2 kW from the grid.
            #
            # surplus = car + export - import - battery (battery power is + discharging), so a
            # discharging house battery never counts as surplus, while a charging one does: the
            # hybrid inverter gives up battery charge before it imports, as before.
            #
            # Instantaneous DSMR, not the 1-min mean or the 15m estimate: car_charger_power is
            # computed from the set current and steps ~2s after the switch, DSMR ~8-10s later; a
            # mean lags by a minute and every current step-down would read as lost surplus (the
            # target_current pattern). delay_off absorbs the remaining DSMR lag and short house
            # spikes (kettle, oven preheat); a real loss of surplus still stops the car a minute
            # later. Quarter-peak protection does not rely on this — max_threshold and
            # target_current's peak budget cover it.
            delay_off = "00:01:00";
            state = ''
              {% set battery = states('sensor.system_house_pv_battery_soc') | int(10) %}
              {% set solar = states('sensor.electricity_solar_power_mean_15m') | float(0) %}
              {% set import_kw = states('sensor.electricity_grid_consumed_power') | float(0) / 1000 %}
              {% set export_kw = states('sensor.electricity_grid_returned_power') | float(0) / 1000 %}
              {% set battery_kw = states('sensor.electricity_battery_power') | float(0) / 1000 %}
              {% set car_kw = states('sensor.car_charger_power') | int(0) / 1000 %}
              {% set surplus_kw = car_kw + export_kw - import_kw - battery_kw %}
              {% set min_car_kw = 6 * 230 / 1000 %}
              {% set import_at_min_kw = min_car_kw - surplus_kw %}
              {{ solar > 1400 and import_at_min_kw < 0.4 and battery > 15 }}
            '';
          }
          {
            name = "system/car_charger/solar_boost";
            unique_id = "system_car_charger_solar_boost";
            icon = "mdi:solar-power-variant";
            state = ''
              {% set soc = states('sensor.system_car_charger_audi_soc') | float(100) %}
              {% set solar = states('sensor.electricity_solar_power_mean_15m') | float(0) %}
              {{ soc <= 80 and solar > 1000 }}
            '';
          }
          {
            # Should target_current charge at full current_cap instead of throttling to available
            # solar? See sensor.system_car_charger_override_mode's `boost` attribute for the
            # per-mode rule this mirrors.
            name = "system/car_charger/boost_active";
            unique_id = "system_car_charger_boost_active";
            icon = "mdi:lightning-bolt";
            state = "{{ state_attr('sensor.system_car_charger_override_mode', 'boost') }}";
          }
          {
            # The charger's own status DP — local and immediate, unlike the Audi Connect API
            # (cloud-polled, minutes behind: on 2026-08-29 this reported plugged_in/charging a
            # full 12 minutes before binary_sensor.audi_a6_sportback_e_tron_plug_state caught
            # up). Use this instead of anything Audi- or phone-derived for "is a car actually
            # attached to the charger".
            name = "system/car_charger/vehicle_connected";
            unique_id = "system_car_charger_vehicle_connected";
            icon = "mdi:ev-plug-type2";
            state = ''
              {{ states('sensor.system_car_charger_status') not in ['available', 'fault_unplugged', 'unavailable', 'unknown'] }}
            '';
          }
          {
            name = "system/car_charger/should_charge";
            unique_id = "system_car_charger_should_charge";
            icon = "mdi:car-electric";
            state = ''
              {% set override = states('input_select.car_charge_override') %}
              {# battery_sufficient (house battery > 10%) must gate ONLY solar charging — draining
                 the house battery to feed the car is wasteful. Grid charging (offpeak / low car
                 SoC / manual on) draws from the grid, so a low house battery must NOT stop it,
                 otherwise a battery drained by peak shaving hard-stops the car overnight. #}
              {% set battery_sufficient = is_state('binary_sensor.solar_battery_sufficient', 'on') %}
              {% set low_soc = is_state('binary_sensor.system_car_charger_low_soc', 'on') %}
              {% set should_charge_offpeak = is_state('binary_sensor.system_car_charger_should_charge_offpeak', 'on') %}
              {% set solar_eligible = is_state('binary_sensor.system_car_charger_solar_charge_eligible', 'on') and battery_sufficient %}
              {# force_on covers 'on' / 'solar+grid boost' / 'solar+grid 16a' plus 'battery drain'
                 phase 1 (house battery still above its 20% floor) — see
                 sensor.system_car_charger_override_mode for the full per-mode table. Phase 2 of
                 battery drain (battery <= 20%) is handled by solar_eligible naturally allowing
                 charging when there is enough solar production. #}
              {% set force_on = state_attr('sensor.system_car_charger_override_mode', 'force_on') %}
              {# Morning battery boost: drain home battery into car before solar arrives. Stops
                 at car_charge_boost_floor — the dynamically sized reserve that still has to
                 bridge the house to sunrise — both here and by clearing the flag outright (see
                 car_charger.morning_battery_boost_done), so midday solar refilling the pack
                 cannot re-arm the boost and force peak-tariff charging in the afternoon. #}
              {% set battery = states('sensor.system_house_pv_battery_soc') | int(0) %}
              {% set boost_floor = states('input_number.car_charge_boost_floor') | int(30) %}
              {% set morning_boost = is_state('input_boolean.car_charge_morning_boost', 'on') and battery > boost_floor %}
              {# House-pack rebalance: only block the car while it would actually
                 compete with it — at/near the knee (PV priority to the pack) or
                 mid grid-TOU charge (shares the 15-min peak budget, see
                 docs/battery-grid-charge-to-100.md). A rebalance run can now span
                 several days of partial sun (pylontech.nix); the car should not
                 sit blocked through every overnight SoC dip in between. Cancel
                 automation.solar_battery_pylontech_rebalance_cancel to unblock
                 outright. #}
              {% set rebalance_active = is_state('input_boolean.solar_battery_rebalance_active', 'on') %}
              {% set rebalance_grid = is_state('input_boolean.solar_battery_rebalance_using_grid', 'on') %}
              {% set rebalance = rebalance_active and (battery >= 97 or rebalance_grid) %}
              {# Peak safeguard (capacity_pause): even 6A would breach the peak, or the battery is
                 peak-shaving — stop rather than add to the overage or drain the reserve. Applies
                 over every mode, including low_soc: a few minutes without topping up is cheaper
                 than a new peak. #}
              {% set capacity_pause = is_state('binary_sensor.system_car_charger_capacity_pause', 'on') %}
              {{ override != 'off' and not rebalance and not capacity_pause and (low_soc or should_charge_offpeak or solar_eligible or force_on or morning_boost) }}
            '';
          }
        ];
      }
    ];

    "automation manual" = [

      # Start charging: triggered when offpeak charging is needed
      (
        ha.automation "system/car_charger.start"
          {
            triggers = [
              (ha.trigger.on "binary_sensor.system_car_charger_should_charge")
              (ha.trigger.on "binary_sensor.system_car_charger_solar_charge_eligible")
              (ha.trigger.state_to "input_select.car_charge_override" "on")
              (ha.trigger.state_to "input_select.car_charge_override" "battery drain")
              (ha.trigger.state_to "input_select.car_charge_override" "solar+grid boost")
              (ha.trigger.state_to "input_select.car_charge_override" "solar+grid 16a")
              (ha.trigger.state "sensor.system_house_pv_battery_soc")
              # Grid peak protection can turn switch.system_car_charger off mid-charge (via
              # car_charger.stop). Re-check every 10m and resume: the `should_charge` on +
              # switch off conditions below mean this only restarts an interrupted charge and is
              # a no-op while already charging or when charging genuinely shouldn't run.
              (ha.trigger.time_pattern_minutes "/10")
              # Also recover promptly if the switch turns off while should_charge is already on
              # (e.g. a stop sequence whose turn_off landed just as should_charge came back on,
              # or a transient EVSE trip). Debounced to 30s so a self-tripping EVSE cannot loop.
              (ha.trigger.off_for "switch.system_car_charger" "00:00:30")
              (ha.trigger.on "binary_sensor.system_car_charger_vehicle_connected")
            ];
            conditions = [
              (ha.condition.on "binary_sensor.system_car_charger_should_charge")
              {
                condition = "template";
                value_template = ''
                  {% set solar_eligible = is_state('binary_sensor.system_car_charger_solar_charge_eligible', 'on') %}
                  {% set override = states('input_select.car_charge_override') in ['on', 'battery drain', 'solar+grid boost', 'solar+grid 16a'] %}
                  {% set battery = states('sensor.system_house_pv_battery_soc') | int(0) %}
                  {% if solar_eligible and not override %}
                    {{ battery >= 15 }}
                  {% else %}
                    true
                  {% endif %}
                '';
              }
              (ha.condition.off "switch.system_car_charger")
              # The charger isn't actually connected to anything unless a car is plugged in —
              # without this, should_charge (which knows nothing about the physical connection)
              # kept firing start every ~10m / on every battery_soc tick while the car was away,
              # and the unplugged EVSE self-tripped back off within seconds each time (36 switch
              # flaps + 34 current writes observed in one 2h15m window on 2026-08-29).
              (ha.condition.on "binary_sensor.system_car_charger_vehicle_connected")
              # Never start charging during a fire alarm. The fire automation cuts the
              # charger as a large load; without this, should_charge would start it
              # straight back up. See smarthome/air_quality/fire_alarm.nix and
              # docs/fire-alarms.md.
              (ha.condition.off "input_boolean.fire_alarm_active")
            ];
            actions = [
              # Ensure charger switch is on
              (ha.action.on "switch.system_car_charger")
              # Reset the ramp baseline to 8A on every start, no matter what current was last set
              # (a stalled ramp, a leftover manual override, a prior self-trip). A cold start at
              # 13-16A is unreliable on this Andalung portable charger; done after turning the
              # switch on, since writing to it while off is known to flip the switch back on.
              (ha.action.set_value "number.system_car_charger_charging_current" 8)
              (ha.action.delay "00:00:15")
              # This sequence runs ~50s, and should_charge can drop inside it (solar
              # eligibility flaps), at which point car_charger.stop turns the switch off. Each
              # step below is guarded so the rest is abandoned rather than run against an off
              # switch: a write while off flips it back on, and the trailing turn_on used to
              # override stop outright (2026-11-14 13:30:27, 36s after stop had run).
              (ha.condition.on "binary_sensor.system_car_charger_should_charge")
              (ha.condition.on "switch.system_car_charger")
              # Gradually ramp current to target
              {
                service = "automation.trigger";
                target.entity_id = "automation.system_car_charger_set_current";
              }
              (ha.action.delay "00:00:10")
              (ha.condition.on "binary_sensor.system_car_charger_should_charge")
              (ha.condition.on "switch.system_car_charger")
              # Set to immediate charging
              (ha.action.set_value "select.system_car_charger_charging_mode" "immediate")
              (ha.action.delay "00:00:10")
              (ha.condition.on "binary_sensor.system_car_charger_should_charge")
              (ha.action.on "switch.system_car_charger")
              (ha.action.delay "00:00:15")
            ];
            max_exceeded = "silent";
          }
      )




      # Set current automation (combines update and set)
      (
        ha.automation "system/car_charger.set_current"
          {
            triggers = [
              # `for` debounces a noisy target: with `mode = restart`, every retrigger cancels the
              # in-flight step delay below and fires an immediate number.set_value. On 2026-08-29 a
              # fast-moving headroom estimate flapped the target 13->10->8->6A in ~2s, which sent
              # three step-down commands to the charger within that same window and it tripped
              # (E5/SuspendedEVSE) 3s later. Only react once the target has held for 30 seconds.
              (ha.trigger.state_for "sensor.system_car_charger_target_current" "00:00:30")
            ];
            conditions = [
              (ha.condition.on "switch.system_car_charger")
            ];
            mode = "restart";
            actions = [
              {
                repeat = {
                  while = [
                    # Re-checked every 45s step: stop may have turned the switch off since the
                    # trigger, and a current write to an off switch flips it back on.
                    (ha.condition.on "switch.system_car_charger")
                    {
                      condition = "template";
                      value_template = ''
                        {% set current = states('number.system_car_charger_charging_current') | int(6) %}
                        {% set target = states('sensor.system_car_charger_target_current') | int(12) %}
                        {{ current != target }}
                      '';
                    }
                  ];
                  sequence = [
                    {
                      service = "number.set_value";
                      target.entity_id = "number.system_car_charger_charging_current";
                      data.value = ''
                        {% set steps = [6, 8, 10, 13, 16] %}
                        {% set current = states('number.system_car_charger_charging_current') | int(6) %}
                        {% set target = states('sensor.system_car_charger_target_current') | int(6) %}
                        {% if target > current %}
                          {% set ns = namespace(val=target) %}
                          {% for s in steps %}
                            {% if s > current and s < ns.val %}
                              {% set ns.val = s %}
                            {% endif %}
                          {% endfor %}
                          {{ ns.val }}
                        {% elif target < current %}
                          {% set ns = namespace(val=target) %}
                          {% for s in steps | reverse %}
                            {% if s < current and s > ns.val %}
                              {% set ns.val = s %}
                            {% endif %}
                          {% endfor %}
                          {{ ns.val }}
                        {% else %}
                          {{ current }}
                        {% endif %}
                      '';
                    }
                    # One step per 45s. Faster than this retrips the charger (E5, 2026-08-29:
                    # three steps in ~2s). 13 -> 6 is three steps, so the floor is reached
                    # after two waits, ~90s.
                    (ha.action.delay "00:00:45")
                  ];
                };
              }
            ];
          }
      )

      

      # Ensure charger is off when not needed
      (
        ha.automation "system/car_charger.stop"
          {
            triggers = [
              (ha.trigger.on "switch.system_car_charger")
              (ha.trigger.on "binary_sensor.car_charger_charging")
              (ha.trigger.off "binary_sensor.system_car_charger_should_charge")
              (ha.trigger.time_pattern_minutes "/10")
            ];
            conditions = [
              (ha.condition.off "binary_sensor.system_car_charger_should_charge")
              # Odd bug, if you call this while off, it puts it on.
              (ha.condition.on "switch.system_car_charger")
            ];
            # Timer + mode are written *before* the turn_off, while the switch is still on:
            # writing either while it is off flips it back on. Written after, they re-enabled
            # the charger 5-10s after every stop (2026-11-14 13:30:37: off at :27, timer write
            # at :37, on again).
            # Re-check should_charge after each delay: if it came back on during the 10s
            # teardown, abort instead of turning off an active charge (2026-12-12: three times
            # in 15m, should_charge recovered mid-stop, start skipped because switch was still
            # on, then stop turned the switch off and left it off until the /10m trigger).
            actions = [
              (ha.action.set_value "number.system_car_charger_timer" 6)
              (ha.action.delay "00:00:05")
              (ha.condition.off "binary_sensor.system_car_charger_should_charge")
              (ha.condition.on "switch.system_car_charger")
              (ha.action.set_value "select.system_car_charger_charging_mode" "delayed_charge")
              (ha.action.delay "00:00:05")
              (ha.action.conditional
                [
                  (ha.condition.off "binary_sensor.system_car_charger_should_charge")
                  (ha.condition.on "switch.system_car_charger")
                ]
                [ (ha.action.off_retry "switch.system_car_charger" { }) ]
                [
                  # should_charge recovered after we already switched to delayed_charge —
                  # restore immediate mode (only while switch is still on, since writing
                  # mode while off flips the switch back on).
                  (ha.action.conditional
                    [
                      (ha.condition.on "binary_sensor.system_car_charger_should_charge")
                      (ha.condition.on "switch.system_car_charger")
                    ]
                    [ (ha.action.set_value "select.system_car_charger_charging_mode" "immediate") ]
                    [ ]
                  )
                ]
              )
            ];
          }
      )

      # Stop and reset the ramp baseline when the car is physically unplugged mid-charge.
      # should_charge/stop above know nothing about the physical connection, so without this an
      # unplug while switch is on left the charger sitting on with no vehicle attached until the
      # next /10m recheck.
      (
        ha.automation "system/car_charger.disconnected"
          {
            triggers = [
              (ha.trigger.off "binary_sensor.system_car_charger_vehicle_connected")
            ];
            conditions = [
              # Odd bug, if you call this while off, it puts it on — only touch the device if we
              # know it's actually on right now.
              (ha.condition.on "switch.system_car_charger")
            ];
            # Current reset before the turn_off, while still on — a write while off flips the
            # switch back on (see car_charger.stop).
            actions = [
              (ha.action.set_value "number.system_car_charger_charging_current" 8)
              (ha.action.delay "00:00:05")
              (ha.action.off_retry "switch.system_car_charger" { })
            ];
            max_exceeded = "silent";
          }
      )

      # Notify (if someone is home):
      #  - 21:50 if the charge override is off (charger won't start tonight)
      #  - 21:55 if either override (charge or current) is not on auto (won't follow the schedule)
      (
        ha.automation "system/car_charger.notify_override_off"
          {
            triggers = [
              { platform = "time"; at = "21:50:00"; id = "off_2150"; }
              { platform = "time"; at = "21:55:00"; id = "notauto_2155"; }
            ];
            conditions = [
              (ha.condition.on "binary_sensor.anyone_home")
            ];
            actions = [
              {
                choose = [
                  {
                    conditions = [
                      { condition = "trigger"; id = "off_2150"; }
                      {
                        condition = "state";
                        entity_id = "input_select.car_charge_override";
                        state = "off";
                      }
                    ];
                    sequence = [
                      (ha.action.notify_targets ha.notify_nathan {
                        title = "Car charger";
                        message = "Override is set to off — charger will not start tonight.";
                        data.actions = [
                          {
                            action = "car_charger_override_auto";
                            title = "Set to auto";
                          }
                        ];
                      })
                    ];
                  }
                  {
                    conditions = [
                      { condition = "trigger"; id = "notauto_2155"; }
                      {
                        condition = "template";
                        value_template = ''
                          {{ not is_state('input_select.car_charge_override', 'auto')
                             or not is_state('input_select.system_car_charger_current_override_a', 'auto') }}
                        '';
                      }
                    ];
                    sequence = [
                      (ha.action.notify_targets ha.notify_nathan {
                        title = "Car charger";
                        message = ''
                          Charger is not on auto — charge: {{ states('input_select.car_charge_override') }}, current: {{ states('input_select.system_car_charger_current_override_a') }}. It won't follow the schedule tonight.
                        '';
                        data.actions = [
                          {
                            action = "car_charger_override_auto";
                            title = "Set both to auto";
                          }
                        ];
                      })
                    ];
                  }
                ];
              }
            ];
          }
      )

      # Handle actionable notification: set both overrides back to auto
      (
        ha.automation "system/car_charger.notify_override_off.handle_action"
          {
            triggers = [
              {
                platform = "event";
                event_type = "mobile_app_notification_action";
                event_data.action = "car_charger_override_auto";
              }
            ];
            conditions = [ ];
            actions = [
              (ha.action.set_value "input_select.car_charge_override" "auto")
              (ha.action.set_value "input_select.system_car_charger_current_override_a" "auto")
            ];
          }
      )

      # "auto + battery" mode: revert to normal auto once the home battery is full enough.
      (
        ha.automation "system/car_charger.battery_mode_auto_revert"
          {
            triggers = [
              (ha.trigger.state "sensor.system_house_pv_battery_soc")
            ];
            conditions = [
              {
                condition = "state";
                entity_id = "input_select.car_charge_override";
                state = "auto + battery";
              }
              {
                condition = "template";
                value_template = ''
                  {{ states('sensor.system_house_pv_battery_soc') | int(0) >= 80 }}
                '';
              }
            ];
            actions = [
              (ha.action.set_value "input_select.car_charge_override" "auto")
            ];
          }
      )

      # Morning battery boost. On a good solar day the pack will be refilled (and would
      # otherwise clip and export at the low injection price), so anything it still holds
      # before sunrise is worth more in the car than in the pack.
      #
      # Runs every 15 min from 05:00. Two jobs, in order:
      #
      #   1. Recompute input_number.car_charge_boost_floor from the HOURLY solar forecast --
      #      how much SoC must stay in the pack to carry the house on its own until the sun
      #      out-produces the baseload. This is the whole point: drain as deep as the day
      #      allows, but never so deep that the house falls back on the grid at 07:00. A dull
      #      morning pushes the crossover later, the deficit up and the floor with it; a bright
      #      one lets the boost run the pack down close to the inverter's own cut-off.
      #      Recomputed on every tick, so a forecast that degrades mid-boost raises the floor
      #      and stops the charge early rather than overshooting.
      #
      #   2. Arm the boost, if the window and the gates allow.
      #
      # Re-evaluated rather than decided once at 05:00: the pack falls ~2-3%/h overnight, so a
      # single 05:00 snapshot samples the window at its lowest point and a battery a few %
      # under the gate loses the whole morning (2026-09-10: 46% at 05:00 vs a 50% gate, car
      # plugged in at 57% until 07:44 -- boost skipped, and it had not fired since 2026-08-08).
      (
        ha.automation "system/car_charger.morning_battery_boost"
          {
            triggers = [
              (ha.trigger.time_pattern_minutes "/15")
            ];
            conditions = [
              # Keep maintaining the floor past the arming window so a running boost stops on a
              # current number; 09:00 matches morning_battery_boost_done's backstop.
              { condition = "time"; after = "05:00:00"; before = "09:00:00"; }
              # Respect manual overrides
              {
                condition = "state";
                entity_id = "input_select.car_charge_override";
                state = "auto";
              }
            ];
            actions = [
              # Fallback hourly forecast if sensor.solar_forecast_today hasn't populated
              # hourly_watts yet (e.g. right after an HA restart).
              {
                service = "forecast_solar.get_forecast";
                data = {
                  config_entry = "{{ config_entry_id('sensor.energy_production_today_remaining') }}";
                  resolution = "hourly";
                };
                response_variable = "solar_fc";
                continue_on_error = true;
              }
              (ha.action.set_value "input_number.car_charge_boost_floor" ''
                {# Walk today's remaining hours until forecast power covers the house, summing
                   the shortfall the pack has to cover in the meantime. Prefer the calibrated
                   ensemble hourly curve (sensor.solar_forecast_today.hourly_watts), falling
                   back to raw forecast_solar.get_forecast. #}
                {% set baseload = states('sensor.electricity_house_baseload_power_mean_60m') | float(300) %}
                {# The 60-min mean is sampled pre-dawn on a sleeping house, so it understates the
                   07:00-09:00 wake-up ramp; uplift rather than trust it flat. 300W is a floor
                   for a cold-start mean that has not filled yet. #}
                {% set need = [baseload, 300] | max * 1.3 %}
                {% set cal_watts = state_attr('sensor.solar_forecast_today', 'hourly_watts') %}
                {% set raw_watts = solar_fc['watts'] if (solar_fc is defined and solar_fc is mapping and 'watts' in solar_fc) else {} %}
                {% set watts_map = cal_watts if (cal_watts is mapping and (cal_watts | length) > 0) else (raw_watts | default({}, true)) %}
                {% set ns = namespace(deficit = 0.0, covered = false) %}
                {% for slot, watts in watts_map | dictsort %}
                  {% set t = as_datetime(slot) | as_local %}
                  {% if not ns.covered and t.date() == now().date()
                        and t >= now().replace(minute=0, second=0, microsecond=0) %}
                    {% if (watts | float(0)) >= need %}
                      {% set ns.covered = true %}
                    {% else %}
                      {# The hour we are standing in only counts for the part still ahead. #}
                      {% set frac = ((60 - now().minute) / 60) if t.hour == now().hour else 1.0 %}
                      {% set ns.deficit = ns.deficit + (need - (watts | float(0))) * frac %}
                    {% endif %}
                  {% endif %}
                {% endfor %}
                {# 83 Wh per SoC point: US5000 (48) + US3000C (35), same constant as
                   solar/battery/charging/remaining_minutes_till_overdischargesoc. #}
                {% set reserve = (ns.deficit / 83) | round(0, 'ceil') | int %}
                {# The inverter stops discharging at number.system_house_pv_overdischarge_soc
                   (15% while there is solar left today; see smarthome/energy/solar/battery.nix)
                   -- below that the house, and the car, silently switch to the grid, which is
                   exactly what this is meant to avoid. That SoC is therefore NOT available to
                   bridge the morning: the reserve has to sit ON TOP of it. Read live rather than
                   hard-coded, so retuning that floor (to 12%, say) automatically retunes how deep
                   the boost may drain. #}
                {% set inverter_floor = states('number.system_house_pv_overdischarge_soc') | int(15) %}
                {# Stop the car here: inverter cut-off + what the house still has to draw before
                   the sun takes over + 2 points of slack for forecast error and for the lag in
                   the SoC sensor the car stops on (aiming exactly would let the inverter cut out
                   from under a still-drawing charger).
                   If the forecast never covers the baseload today, `covered` stays false and the
                   deficit runs to the end of the day -- the floor lands high and the boost simply
                   never arms. That is the correct answer for a dull day. #}
                {{ [ inverter_floor + reserve + 2, 60 ] | min }}
              '')
              (ha.action.conditional
                [
                  # Arming window proper. Past 07:00 the sun is taking over and the car should
                  # be on solar, not on the pack.
                  { condition = "time"; after = "05:00:00"; before = "07:00:00"; }
                  # Don't re-arm within the same morning after the floor cleared it.
                  (ha.condition.off "input_boolean.car_charge_morning_boost")
                  # Only worthwhile on a good solar day -- the pack has to be confident of being
                  # refilled before we empty it into the car.
                  {
                    condition = "template";
                    value_template = ''
                      {{ states('sensor.solar_forecast_today_remaining') | float(states('sensor.energy_production_today_remaining') | float(0)) >= 9 }}
                    '';
                  }
                  # Enough above the floor to be worth starting: 8 points is ~0.66 kWh, roughly
                  # 13 min at 13A. Below that the boost would arm for almost no transfer.
                  {
                    condition = "template";
                    value_template = ''
                      {% set battery = states('sensor.system_house_pv_battery_soc') | int(0) %}
                      {% set floor = states('input_number.car_charge_boost_floor') | int(60) %}
                      {{ battery >= floor + 8 }}
                    '';
                  }
                  # Pointless unless a car is actually attached with room to take the charge.
                  (ha.condition.on "binary_sensor.system_car_charger_vehicle_connected")
                  {
                    condition = "template";
                    value_template = ''
                      {{ states('sensor.system_car_charger_audi_soc') | float(100) < 90 }}
                    '';
                  }
                ]
                [ (ha.action.on "input_boolean.car_charge_morning_boost") ]
                [ ]
              )
            ];
          }
      )

      # Clear morning_boost once it has done its job. Without this the flag stays on until
      # 21:00, and should_charge's `battery > floor` gate goes true again the moment midday
      # solar refills the pack -- forcing the car on through peak hours with no solar or tariff
      # check. Clear at the floor, and at 09:00 as a backstop if the pack never got there (car
      # unplugged early, boost never actually drew).
      (
        ha.automation "system/car_charger.morning_battery_boost_done"
          {
            triggers = [
              (ha.trigger.template_for ''
                {% set battery = states('sensor.system_house_pv_battery_soc') | int(100) %}
                {% set floor = states('input_number.car_charge_boost_floor') | int(30) %}
                {{ is_state('input_boolean.car_charge_morning_boost', 'on') and battery <= floor }}
              '' "00:03:00")
              { platform = "time"; at = "09:00:00"; }
            ];
            conditions = [
              (ha.condition.on "input_boolean.car_charge_morning_boost")
            ];
            actions = [
              (ha.action.off "input_boolean.car_charge_morning_boost")
            ];
          }
      )

      # "battery drain" mode: notify when the house battery hits 20% (phase 1 → phase 2).
      # No override change needed — the should_charge and target_current templates automatically
      # switch to solar-only once battery_drain_force becomes false at the 20% floor.
      (
        ha.automation "system/car_charger.battery_drain_phase_transition"
          {
            triggers = [
              (ha.trigger.state "sensor.system_house_pv_battery_soc")
            ];
            conditions = [
              {
                condition = "state";
                entity_id = "input_select.car_charge_override";
                state = "battery drain";
              }
              {
                condition = "template";
                value_template = ''
                  {{ states('sensor.system_house_pv_battery_soc') | int(100) <= 20 }}
                '';
              }
            ];
            actions = [
              (ha.action.notify_targets ha.notify_nathan {
                title = "Car charger";
                message = "House battery at {{ states('sensor.system_house_pv_battery_soc') }}% — switching to solar-only charging.";
                data.actions = [
                  {
                    action = "car_charger_override_auto";
                    title = "Set to auto";
                  }
                ];
              })
            ];
          }
      )

      # 21:00 — plan tomorrow's charge. Reset the grid ceiling to the default (70%, or 75%
      # when tomorrow's solar forecast is under 12 kWh, since solar will top up less), work
      # out whether tomorrow will be sunny (conservative solar forecast + weather.sxw
      # condition), then ask (actionable notification) how the car will be used. No answer
      # keeps that default. See handle_action below.
      (
        ha.automation "system/car_charger.plan_tomorrow"
          {
            triggers = [
              { platform = "time"; at = "21:00:00"; }
            ];
            conditions = [ ];
            actions = [
              # Reset to the default before (re)asking, so an unanswered night lands on it
              # and yesterday's choice never lingers. 75% on a dull day (< 12 kWh forecast).
              (ha.action.set_value "input_number.car_charge_grid_target"
                "{{ 75 if (states('sensor.solar_forecast_tomorrow') | float(states('sensor.energy_production_tomorrow') | float(0))) < 12 else 70 }}")
              # Clear morning boost so it re-evaluates fresh at 05:00 tomorrow.
              (ha.action.off "input_boolean.car_charge_morning_boost")
              # Pull tomorrow's forecast (weather.sxw supports daily forecasts).
              {
                service = "weather.get_forecasts";
                target.entity_id = "weather.sxw";
                data.type = "daily";
                response_variable = "fc";
                continue_on_error = true;
              }
              # Store the sunny assessment for the notification message.
              (ha.action.conditional
                [
                  (ha.condition.template ''
                    {% set t = (now() + timedelta(days=1)).date() %}
                    {% set ns = namespace(cond='unknown') %}
                    {% if fc is defined and fc is mapping and 'weather.sxw' in fc %}
                      {% for f in fc['weather.sxw'].forecast %}
                        {% if as_datetime(f.datetime).date() == t %}{% set ns.cond = f.condition %}{% endif %}
                      {% endfor %}
                    {% endif %}
                    {# sensor.solar_forecast_tomorrow is already seasonally & weather calibrated
                       (unbiased expected kWh; see docs/solar-forecast.md), so compare directly
                       against real kWh thresholds. #}
                    {% set prod = states('sensor.solar_forecast_tomorrow') | float(states('sensor.energy_production_tomorrow') | float(0)) %}
                    {% set clear = ns.cond in ['sunny', 'partlycloudy', 'clear-night', 'windy-variant'] %}
                    {{ (clear and prod >= 9) or prod >= 12 }}
                  '')
                ]
                [ (ha.action.on "input_boolean.car_charge_sunny_tomorrow") ]
                [ (ha.action.off "input_boolean.car_charge_sunny_tomorrow") ])
              (ha.action.notify_targets ha.notify_nathan {
                title = "Car charge plan for tomorrow";
                message = ''
                  {% set fc_tom = states('sensor.solar_forecast_tomorrow') | float(none) %}
                  {% set lo = state_attr('sensor.solar_forecast_tomorrow', 'conservative_kwh') | float(none) %}
                  {% set hi = state_attr('sensor.solar_forecast_tomorrow', 'optimistic_kwh') | float(none) %}
                  Solar forecast ~{{ (fc_tom if fc_tom is not none else states('sensor.energy_production_tomorrow') | float(0)) | round(1) }} kWh{% if lo is not none and hi is not none %} ({{ lo | round(0) }}–{{ hi | round(0) }}){% endif %}. {% if is_state('input_boolean.car_charge_sunny_tomorrow', 'on') %}☀️ Sunny.{% else %}☁️ Dull.{% endif %}
                  No reply: {{ states('input_number.car_charge_grid_target') | float(70) | round(0) }}%. "Stay home" 50% (solar tops up) · "2 days driving" 70% · "Long drive" 100%.
                '';
                data = {
                  tag = "car_charge_plan";
                  actions = [
                    { action = "car_charge_plan_stay_home"; title = "🏠 Stay home"; }
                    { action = "car_charge_plan_drive_2days"; title = "🚗 2 days driving"; }
                    { action = "car_charge_plan_long_drive"; title = "🛣️ Long drive"; }
                  ];
                };
              })
            ];
          }
      )

      # Handle the plan_tomorrow reply: set the overnight grid ceiling and make sure charging
      # will actually run (override back to auto). Confirm back on the same notification tag.
      (
        ha.automation "system/car_charger.plan_tomorrow.handle_action"
          {
            triggers = [
              {
                platform = "event";
                event_type = "mobile_app_notification_action";
                event_data.action = "car_charge_plan_stay_home";
                id = "stay_home";
              }
              {
                platform = "event";
                event_type = "mobile_app_notification_action";
                event_data.action = "car_charge_plan_drive_2days";
                id = "drive_2days";
              }
              {
                platform = "event";
                event_type = "mobile_app_notification_action";
                event_data.action = "car_charge_plan_long_drive";
                id = "long_drive";
              }
            ];
            conditions = [ ];
            actions = [
              # An explicit plan implies I want charging tonight — clear a lingering "off".
              (ha.action.set_value "input_select.car_charge_override" "auto")
              {
                choose = [
                  # Stay home: grid guarantees 50%, solar tops up the rest during the day.
                  {
                    conditions = [ { condition = "trigger"; id = "stay_home"; } ];
                    sequence = [
                      (ha.action.set_value "input_number.car_charge_grid_target" 50)
                    ];
                  }
                  # 2 days driving: need reliable range, grid to 70%.
                  {
                    conditions = [ { condition = "trigger"; id = "drive_2days"; } ];
                    sequence = [
                      (ha.action.set_value "input_number.car_charge_grid_target" 70)
                    ];
                  }
                  # Long drive: fill from the grid overnight.
                  {
                    conditions = [ { condition = "trigger"; id = "long_drive"; } ];
                    sequence = [
                      (ha.action.set_value "input_number.car_charge_grid_target" 100)
                    ];
                  }
                ];
              }
              (ha.action.notify_targets ha.notify_nathan {
                title = "Car charge plan for tomorrow";
                message = ''
                  Grid-charging to {{ states('input_number.car_charge_grid_target') | float(70) | round(0) }}% tonight.
                '';
                data.tag = "car_charge_plan";
              })
            ];
          }
      )

    ];

  };
}