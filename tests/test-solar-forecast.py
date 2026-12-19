#!/usr/bin/env python3
"""Hermetic unit tests for smarthome/energy/solar/forecast.nix Jinja2 model.

Accepts the rendered computeSolarModelTemplate via --template <file>.
Simulates Home Assistant's Jinja2 environment + ScriptVariables.render_complex
(ast.literal_eval) across seasons, weather regimes, DST/year boundaries,
intraday calibration, and provider outages.
"""

import argparse
import ast
import math
import sys
from datetime import datetime, timedelta, timezone
from zoneinfo import ZoneInfo

import jinja2

TZ = ZoneInfo("Europe/Brussels")
UTC = timezone.utc


def make_env(now_dt, entity_states, entity_attrs):
    env = jinja2.Environment()

    def f_float(v, default=0.0):
        try:
            if v is None or v in ("unknown", "unavailable", "none", ""):
                return default
            return float(v)
        except (ValueError, TypeError):
            return default

    def f_int(v, default=0):
        try:
            if v is None or v in ("unknown", "unavailable", "none", ""):
                return default
            return int(float(v))
        except (ValueError, TypeError):
            return default

    def f_as_timestamp(v):
        if isinstance(v, datetime):
            return v.timestamp()
        return datetime.fromisoformat(str(v).replace("Z", "+00:00")).timestamp()

    def f_timestamp_custom(ts, fmt, local=True):
        tz = TZ if local else UTC
        return datetime.fromtimestamp(float(ts), tz=tz).strftime(fmt)

    env.filters["float"] = f_float
    env.filters["int"] = f_int
    env.filters["as_timestamp"] = f_as_timestamp
    env.filters["timestamp_custom"] = f_timestamp_custom
    env.filters["min"] = min
    env.filters["max"] = max

    env.globals.update({
        "pi": math.pi,
        "sin": math.sin,
        "cos": math.cos,
        "timedelta": timedelta,
        "now": lambda: now_dt,
        "as_timestamp": f_as_timestamp,
        "states": lambda eid: entity_states.get(eid, "unknown"),
        "state_attr": lambda eid, attr: entity_attrs.get((eid, attr)),
    })
    return env


def mk_wx_day(date_str, cloud, rain, hum, temp):
    return [
        {
            "datetime": f"{date_str}T{h:02d}:00:00+00:00",
            "cloud_coverage": cloud,
            "precipitation": rain,
            "humidity": hum,
            "temperature": temp,
        }
        for h in range(0, 24)
    ]


def mk_fs_day(date_str, total_kwh, shape=None):
    # Distribute total_kwh across 07..16 UTC
    weights = shape or [0.02, 0.06, 0.11, 0.16, 0.18, 0.18, 0.14, 0.09, 0.04, 0.02]
    s = sum(weights)
    return {
        f"{date_str}T{h:02d}:00:00+00:00": round(total_kwh * 1000.0 * w / s, 1)
        for h, w in zip(range(7, 17), weights)
    }


def eval_model(tpl_text, now_dt, fc_met=None, fc_owm=None, fc_solar=None,
               entity_states=None, entity_attrs=None):
    states = {
        "sensor.system_house_pv_pv_today_energy_generation": "0.0",
        "sensor.energy_production_today": "unknown",
        "sensor.energy_production_today_remaining": "unknown",
        "sensor.energy_production_tomorrow": "unknown",
    }
    if entity_states:
        states.update(entity_states)
    attrs = {
        ("zone.home", "latitude"): 51.0,
        ("zone.home", "longitude"): 4.4,
    }
    if entity_attrs:
        attrs.update(entity_attrs)

    env = make_env(now_dt, states, attrs)
    ctx = {}
    if fc_met is not None:
        ctx["fc_met"] = fc_met
    if fc_owm is not None:
        ctx["fc_owm"] = fc_owm
    if fc_solar is not None:
        ctx["fc_solar"] = fc_solar
    raw = env.from_string(tpl_text).render(**ctx).strip()
    # HA's ScriptVariables.render_complex uses ast.literal_eval on rendered strings
    parsed = ast.literal_eval(raw)
    assert isinstance(parsed, dict), f"Expected dict, got {type(parsed)}"
    assert "today" in parsed and "tomorrow" in parsed
    return parsed


def run_tests(tpl_text):
    passed = 0

    def check(name, cond, detail=""):
        nonlocal passed
        if not cond:
            raise AssertionError(f"FAIL [{name}]: {detail}")
        print(f"  PASS: {name}")
        passed += 1

    # 1. Winter rainy overcast vs winter clear sky (Dec 19 -> Dec 20)
    now_dec = datetime(2026, 12, 19, 20, 55, tzinfo=TZ)
    wx_rain = {"weather.sxw": {"forecast": mk_wx_day("2026-12-20", 100, 0.5, 92, 8.0)}}
    wx_rain_owm = {"weather.openweathermap": {"forecast": mk_wx_day("2026-12-20", 100, 0.4, 92, 9.0)}}
    fs_dec_dull = {"wh_period": mk_fs_day("2026-12-20", 1.8)}
    r_dull = eval_model(tpl_text, now_dec, wx_rain, wx_rain_owm, fs_dec_dull)
    tom_dull = r_dull["tomorrow"]
    check(
        "Winter rainy overcast stays low (< 2.0 kWh) with seasonal mult < 1",
        0.5 <= tom_dull["kwh"] <= 2.0 and 0.85 <= tom_dull["seasonal_multiplier"] <= 0.92,
        f"got {tom_dull}",
    )
    check(
        "Uncertainty bounds ordered: conservative <= kwh <= optimistic <= clear_sky",
        tom_dull["conservative_kwh"] <= tom_dull["kwh"] <= tom_dull["optimistic_kwh"] <= tom_dull["clear_sky_kwh"],
        f"got {tom_dull}",
    )

    wx_clr = {"weather.sxw": {"forecast": mk_wx_day("2026-12-20", 5, 0.0, 55, 5.0)}}
    wx_clr_owm = {"weather.openweathermap": {"forecast": mk_wx_day("2026-12-20", 5, 0.0, 55, 5.0)}}
    fs_dec_clr = {"wh_period": mk_fs_day("2026-12-20", 9.0)}
    r_wclr = eval_model(tpl_text, now_dec, wx_clr, wx_clr_owm, fs_dec_clr)
    check(
        "Winter clear sky much higher than rainy overcast (> 7.5 kWh)",
        r_wclr["tomorrow"]["kwh"] >= 7.5 and r_wclr["tomorrow"]["kwh"] <= r_wclr["tomorrow"]["clear_sky_kwh"] * 1.05,
        f"got {r_wclr['tomorrow']}",
    )

    # 2. Summer clear sky: Forecast.Solar underestimates ~18 kWh -> calibrated ~25 kWh!
    now_jun = datetime(2026, 6, 15, 20, 55, tzinfo=TZ)
    wx_sum_m = {"weather.sxw": {"forecast": mk_wx_day("2026-06-16", 10, 0.0, 50, 24.0)}}
    wx_sum_o = {"weather.openweathermap": {"forecast": mk_wx_day("2026-06-16", 10, 0.0, 50, 24.0)}}
    fs_sum = {"wh_period": mk_fs_day("2026-06-16", 18.0)}
    r_sum = eval_model(tpl_text, now_jun, wx_sum_m, wx_sum_o, fs_sum)
    tom_sum = r_sum["tomorrow"]
    check(
        "Summer seasonal multiplier uplifts Forecast.Solar (~1.38-1.45x)",
        1.38 <= tom_sum["seasonal_multiplier"] <= 1.45 and tom_sum["forecast_solar_calibrated_kwh"] > 24.0,
        f"got {tom_sum}",
    )
    check(
        "Summer clear day predicts 23-28 kWh (matching real 2024-2026 roof)",
        23.0 <= tom_sum["kwh"] <= 28.5 and 27.0 <= tom_sum["clear_sky_kwh"] <= 28.5,
        f"got {tom_sum}",
    )

    # 3. Multi-provider weather blending (Met.no 0% cloud + OWM 100% cloud = 50% blend)
    wx_m0 = {"weather.sxw": {"forecast": mk_wx_day("2026-06-16", 0, 0.0, 60, 20.0)}}
    wx_o100 = {"weather.openweathermap": {"forecast": mk_wx_day("2026-06-16", 100, 0.0, 60, 20.0)}}
    r_blend = eval_model(tpl_text, now_jun, wx_m0, wx_o100, fs_sum)
    r_m_only = eval_model(tpl_text, now_jun, wx_m0, None, fs_sum)
    r_o_only = eval_model(tpl_text, now_jun, None, wx_o100, fs_sum)
    check(
        "Multi-NWP blend sits strictly between Met-only and OWM-only",
        r_o_only["tomorrow"]["weather_kwh"] < r_blend["tomorrow"]["weather_kwh"] < r_m_only["tomorrow"]["weather_kwh"]
        and r_blend["tomorrow"]["cloud_avg_pct"] == 50,
        f"o={r_o_only['tomorrow']['weather_kwh']} b={r_blend['tomorrow']['weather_kwh']} m={r_m_only['tomorrow']['weather_kwh']}",
    )

    # 4. Graceful degradation when providers fail
    r_no_hr_fs = eval_model(
        tpl_text, now_jun, wx_sum_m, wx_sum_o, None,
        entity_states={"sensor.energy_production_tomorrow": "18.0"},
    )
    check(
        "Missing hourly Forecast.Solar falls back to daily sensor",
        abs(r_no_hr_fs["tomorrow"]["kwh"] - tom_sum["kwh"]) < 1.5
        and "forecast_solar" in r_no_hr_fs["tomorrow"]["sources"],
        f"got {r_no_hr_fs['tomorrow']}",
    )
    r_all_down = eval_model(tpl_text, now_jun, None, None, None)
    check(
        "All 3 providers down falls back to seasonal clear-sky baseline without error",
        10.0 <= r_all_down["tomorrow"]["kwh"] <= 15.0 and r_all_down["tomorrow"]["sources"] == [],
        f"got {r_all_down['tomorrow']}",
    )

    # 5. Year-boundary wrap (Dec 31 -> Jan 1)
    now_nye = datetime(2026, 12, 31, 20, 55, tzinfo=TZ)
    r_nye = eval_model(tpl_text, now_nye, None, None, None)
    check(
        "Year wrap (Dec 31 -> Jan 1) clear-sky interpolates between Dec (10.0) and Jan (13.8)",
        11.0 <= r_nye["tomorrow"]["clear_sky_kwh"] <= 13.0,
        f"got {r_nye['tomorrow']['clear_sky_kwh']}",
    )

    # 6. DST boundary smoothness (Mar 28 CET -> Mar 29 CEST)
    now_dst = datetime(2026, 3, 28, 20, 55, tzinfo=TZ)
    r_dst = eval_model(tpl_text, now_dst, None, None, None)
    check(
        "Spring DST transition clear-sky smoothly increases from Mar 28 to Mar 29",
        0.0 < (r_dst["tomorrow"]["clear_sky_kwh"] - r_dst["today"]["clear_sky_kwh"]) < 0.3,
        f"tod={r_dst['today']['clear_sky_kwh']} tom={r_dst['tomorrow']['clear_sky_kwh']}",
    )

    # 7. Intraday calibration at 12:00 CEST on a summer day
    now_noon = datetime(2026, 6, 15, 12, 0, tzinfo=TZ)
    wx_noon_m = {"weather.sxw": {"forecast": mk_wx_day("2026-06-15", 50, 0.0, 65, 20.0)}}
    fs_noon = {"wh_period": mk_fs_day("2026-06-15", 14.0)}
    r_hi = eval_model(
        tpl_text, now_noon, wx_noon_m, None, fs_noon,
        entity_states={"sensor.system_house_pv_pv_today_energy_generation": "11.0"},
    )
    r_lo = eval_model(
        tpl_text, now_noon, wx_noon_m, None, fs_noon,
        entity_states={"sensor.system_house_pv_pv_today_energy_generation": "1.5"},
    )
    check(
        "Intraday calibration nudges remaining UP on sunny morning and DOWN on gloomy morning",
        r_hi["today"]["intraday_factor"] > 1.1
        and r_lo["today"]["intraday_factor"] < 0.9
        and r_hi["today"]["remaining_kwh"] > r_lo["today"]["remaining_kwh"],
        f"hi={r_hi['today']['intraday_factor']} ({r_hi['today']['remaining_kwh']}), lo={r_lo['today']['intraday_factor']} ({r_lo['today']['remaining_kwh']})",
    )
    check(
        "today.kwh equals actual_so_far + remaining_kwh",
        abs(r_hi["today"]["kwh"] - (r_hi["today"]["actual_so_far_kwh"] + r_hi["today"]["remaining_kwh"])) < 0.02,
        f"got {r_hi['today']}",
    )

    print(f"OK: {passed} solar forecast tests passed")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--template", required=True, help="Path to file containing the Jinja2 template")
    args = ap.parse_args()
    with open(args.template) as fh:
        tpl_text = fh.read()
    run_tests(tpl_text)


if __name__ == "__main__":
    main()
