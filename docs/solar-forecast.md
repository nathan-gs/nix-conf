# Calibrated Solar Production Forecast

**Implemented in:** `smarthome/energy/solar/forecast.nix`  
**Refit script:** `manual/fit-solar-forecast.py`  
**Data source:** Home Assistant MariaDB `hass.statistics` (2023-03-29 → 2026-12-19, ~32,600 hourly rows)

## Why Forecast.Solar alone wasn't enough

Analysis of 3.75 years of actual PV generation (`pv_power_1` + `pv_power_2` / `pv_today_energy_generation`) against Forecast.Solar (`power_production_now` and `energy_production_*`) revealed four systematic failure modes:

1. **Strong seasonal bias in Forecast.Solar.** In 2026, actual/Forecast.Solar follows a smooth annual sinusoid:
   - Winter (Jan/Feb/Nov/Dec): **0.89–1.01×** (slight overestimate)
   - Shoulder (Mar/Apr/Sep/Oct): **1.12–1.27×**
   - Summer (May–Jul): **1.44–1.54×** — Forecast.Solar underestimated by **5–6 kWh/day** (`R² = -0.38` in May–Aug, worse than predicting a flat seasonal mean!).
   - Downstream, `car_charger.plan_tomorrow` (`< 12 kWh` threshold) misclassified **26%** of days and had a manual workaround comment (`energy_production_tomorrow always underestimates`).

2. **Two differently oriented PV strings + local winter shading.**
   - String 1 (`pv_power_1`): ~2.3 kW peak around 12:00–13:00 CET / 13:00–14:00 CEST (SSW).
   - String 2 (`pv_power_2`): ~1.0 kW peak around 14:00–15:00 CET / 15:00–16:00 CEST (WSW).
   - In December, clear-sky output drops sharply at **13:00 UTC (14:00 CET)** (`2115 W → 1177 W → 917 W`) due to a low-sun shading obstruction that no generic plane model knows about.
   - Note: 2023 peak output was ~8% higher than 2024–2026 (27.7 vs 24.8 kWh P95 in summer), while 2024–2026 are flat; clear-sky is therefore fitted strictly on **2024–2026**.

3. **Strongly seasonal cloud attenuation (the winter overcast cliff).**
   - At 95–100% cloud cover, clearness index $k_t = P_{\text{actual}} / P_{\text{clear}}$ is **0.458** in summer (high sun penetrates cloud decks) vs **0.178** in winter (low sun traverses 3–5× longer slant path through stratus).
   - Precipitation cuts overcast output in half again: dry overcast (`rain == 0`) averages $k_t = 0.48$, light rain (`0–1 mm/h`) $0.24$, heavier rain (`≥ 1 mm/h`) $0.14$.
   - Relative humidity ($r = -0.53$) separates thick low stratus/fog from thin high cirrus nearly as strongly as cloud cover itself ($r = -0.52$).

4. **Long-term verification gap.** Forecast.Solar's `energy_production_*` entities set `device_class: energy` with no `state_class`, so HA's recorder never saved them in long-term `statistics` (only 10 days in `states`).

## Model architecture

Implemented as a trigger-based Home Assistant template in `smarthome/energy/solar/forecast.nix` (runs every 30 min, at `20:55` right before `car_charger.plan_tomorrow`, and on HA startup after a 30s delay). All service calls use `continue_on_error: true`, so any single API outage degrades gracefully.

### 1. Empirical roof clear-sky envelope $P_{\text{clear}}(\text{doy}, h_{\text{UTC}})$
- 12 mid-month anchors × 16 UTC hours (`04:00–19:00 UTC`), fitted as the 96th percentile of `pv_power_1 + pv_power_2` across 2024–2026, circularly interpolated by day-of-year.
- Indexed in **UTC**, not local time, so there is zero discontinuity across March/October DST transitions.
- Captures both string azimuths, inverter ceiling (~3.4 kW), and the December 13:00 UTC shading notch automatically.

### 2. Multi-NWP seasonal weather transmittance $k_t$
- Pulls 48h hourly forecasts from **both** `weather.sxw` (Met.no) and `weather.openweathermap` (OWM One Call 3.0) and averages `cloud_coverage`, `precipitation`, `humidity`, and `temperature` per UTC hour (reducing day-ahead NWP variance; falls back to whichever provider responds).
- Note: `uv_index` is intentionally excluded because Met.no and OWM use different UV attenuation scales.
- Transmittance model (ridge WLS on 2024 + 2026 daylight hours, clamped to `[0.04, 1.05]`):
  $$k_t = 1.1843 - 0.2737\,c - 0.0309\,\text{ov} - 0.1914\,\text{ov}(1 - \sin e) + 0.1406\,c \sin e - 0.1703\,\mathbb{1}_{\text{rain}>0.05} - 0.1780\,\frac{\min(\text{rain}, 5)}{5} - 0.6252\,h + 0.0640\,\frac{T - 12}{15}$$
  where $c = \text{cloud}/100$, $\text{ov} = \max(0, (c - 0.85)/0.15)$ captures the solid-overcast cliff, $\sin e$ is solar elevation sine at `zone.home`, $h = \text{humidity}/100$, and $T$ is temperature (°C).

### 3. Seasonal Forecast.Solar calibration & ensemble
- De-biases Forecast.Solar hourly `wh_period` (and daily sensor fallback) via:
  $$m(\text{doy}) = 1.1475 - 0.2695\cos\!\left(\frac{2\pi\,\text{doy}}{365.25}\right) + 0.0388\sin\!\left(\frac{2\pi\,\text{doy}}{365.25}\right)$$
  (~0.89 in January → ~1.41 in July).
- Blends **65% weather+clear-sky + 35% calibrated Forecast.Solar** per hour (falling back to 100% of whichever side is available, or `0.45 × clear_sky` if all 3 feeds are simultaneously down).

### 4. Intraday shrinkage calibration (`today_remaining` & `today`)
- Compares actual PV generated so far (`sensor.system_house_pv_pv_today_energy_generation`) against calibrated expected output for elapsed hours $E_{\text{past}}$:
  $$\alpha = \frac{E_{\text{past}}}{E_{\text{past}} + 2.5}, \qquad f_{\text{intra}} = 1 + 0.5\,\alpha\left(\text{clip}\!\left(\frac{E_{\text{actual}}}{\max(E_{\text{past}}, 0.2)}, 0.4, 1.8\right) - 1\right)$$
- Scales remaining hours by $f_{\text{intra}}$ (clamped to `1.05 × clear_sky_remaining`) and sets `today = actual_so_far + today_remaining`.

## Out-of-sample validation (2026 Leave-One-Month-Out CV, 332 days)

| Model | Overall MAE | Overall RMSE | Overall $R^2$ | Bias | Acc @ 12 kWh | Winter MAE | Shoulder MAE | Summer MAE |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| Seasonal climatology | 4.31 kWh | 5.13 kWh | 0.526 | -0.56 | 78.5% | — | — | — |
| **Raw Forecast.Solar** | **3.87 kWh** | **4.98 kWh** | **0.553** | **-2.67** | **74.1%** | 2.27 kWh | 3.41 kWh | 5.53 kWh |
| Seasonally calibrated FC | 2.94 kWh | 3.67 kWh | 0.757 | -0.49 | 84.0% | 2.30 kWh | 3.07 kWh | 3.29 kWh |
| **Ensemble (obs weather)** | **2.32 kWh** | **2.90 kWh** | **0.849** | **+0.07** | **87.3%** | **2.12 kWh** | **2.19 kWh** | **2.60 kWh** |
| **Ensemble (+15% day-ahead cloud noise)** | **2.40 kWh** | **2.97 kWh** | **0.842** | **+0.17** | **86.7%** | — | — | — |

Intraday `today_remaining` MAE on 2026 (with 15% simulated forecast error):
- At 10:00 local: `3.68 → 2.28 kWh`
- At 12:00 local: `2.98 → 1.81 kWh`
- At 14:00 local: `2.10 → 1.26 kWh`

## Entities

All three use `unit_of_measurement: kWh` and `state_class: measurement` (omitting `device_class: energy`, which forbids `measurement` in HA) so HA records hourly long-term `statistics` in MariaDB for ongoing accuracy verification.

| Entity | Meaning | Key attributes |
|---|---|---|
| `sensor.solar_forecast_tomorrow` | Expected day-ahead PV production (kWh) | `conservative_kwh` (P20), `optimistic_kwh` (P80), `clear_sky_kwh`, `weather_kwh`, `forecast_solar_raw_kwh`, `forecast_solar_calibrated_kwh`, `seasonal_multiplier`, `cloud_avg_pct`, `rain_mm`, `sources`, `hourly_watts` |
| `sensor.solar_forecast_today` | Actual so far + calibrated remaining (kWh) | `actual_so_far_kwh`, `remaining_kwh`, `intraday_factor`, `clear_sky_kwh`, `weather_remaining_kwh`, `forecast_solar_*`, `hourly_watts` |
| `sensor.solar_forecast_today_remaining` | Calibrated remaining PV today (kWh) | `unadjusted_kwh`, `intraday_factor`, `clear_sky_remaining_kwh`, `forecast_solar_raw_remaining_kwh`, `hourly_watts` |

### Consumers wired
- `smarthome/car/car_charger/tuya.nix`: `plan_tomorrow` (21:00 grid ceiling, sunny flag, notification with P20–P80 range), `morning_battery_boost` (calibrated `hourly_watts` + `>= 9 kWh` gate), `target_current`.
- `smarthome/energy/solar/battery.nix`: `overdischargesoc_target` (`> 4 kWh`), `forcechargesoc_target` (`> 3 kWh`).
- `smarthome/energy/solar/pylontech.nix`: `rebalance_solar_enough` + notification.
- `smarthome/energy/demand_management.nix`: `run_now`.
- `smarthome/hvac/vaillant.nix` & `smarthome/hvac/electric_heating.nix`: `> 6 kWh` solar heating gate.
- `smarthome/dashboards/energy.yaml`: displayed alongside raw Forecast.Solar entities.

Every consumer falls back to the corresponding `sensor.energy_production_*` entity if a `solar_forecast_*` sensor is unavailable.

## Re-fitting

Re-run whenever PV hardware, shading, or Forecast.Solar configuration changes:

```sh
nix-shell -p "python3.withPackages (ps: [ ps.numpy ])" --run \
  "python3 manual/fit-solar-forecast.py"
```

Paste the printed `clearSkyUtcWatts`, `ktCoeffs`, `fcSeasonal`, and updated `lastFitted` date into `smarthome/energy/solar/forecast.nix` and run `./tests/run-tests.sh` + `nix flake check`. A yearly HA reminder (`automation.solar_forecast_yearly_refit_reminder`) fires on January 5 once `lastFitted` is at least 300 days old.
