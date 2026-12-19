#!/usr/bin/env python3
"""Refit and cross-validate the solar production forecast model from HA MariaDB history.

Usage:
  nix-shell -p "python3.withPackages (ps: [ ps.numpy ])" --run \
    "python3 manual/fit-solar-forecast.py --tsv /path/to/stats.tsv"

Or query MariaDB directly (reads hass password from /etc/nixos/secrets/flake.nix):
  nix-shell -p "python3.withPackages (ps: [ ps.numpy ])" --run \
    "python3 manual/fit-solar-forecast.py"

Outputs:
  - Leave-one-month-out cross-validation metrics (overall + by season)
  - Ready-to-paste Nix bindings for smarthome/energy/solar/forecast.nix
"""

import argparse
import csv
import io
import math
import os
import re
import subprocess
from collections import defaultdict
from datetime import datetime
from zoneinfo import ZoneInfo
import numpy as np

TZ = ZoneInfo("Europe/Brussels")
UTC = ZoneInfo("UTC")

STAT_ENTITIES = {
    "sensor.system_house_pv_pv_today_energy_generation": "pv_today",
    "sensor.system_house_pv_pv_power_1": "pv1",
    "sensor.system_house_pv_pv_power_2": "pv2",
    "sensor.electricity_solar_power": "solar_power",
    "sensor.power_production_now": "fc_now",
    "sensor.openweathermap_cloud_coverage": "cloud",
    "sensor.openweathermap_temperature": "temp",
    "sensor.openweathermap_humidity": "humidity",
    "sensor.openweathermap_rain": "rain",
}

MID_DOYS = [15, 46, 74, 105, 135, 166, 196, 227, 258, 288, 319, 349]


def read_hass_db_password(secrets_path="/etc/nixos/secrets/flake.nix"):
    txt = open(secrets_path).read()
    m = re.search(r"mariadb\s*=\s*\{([^}]*)\}", txt, re.S)
    if not m:
        raise RuntimeError(f"Could not locate mariadb block in {secrets_path}")
    m2 = re.search(r'hass\s*=\s*"([^"]+)"', m.group(1))
    if not m2:
        raise RuntimeError(f"Could not locate mariadb.hass in {secrets_path}")
    return m2.group(1)


def query_mariadb():
    env = dict(os.environ, MYSQL_PWD=read_hass_db_password())
    ent_list = ", ".join(f"'{k}'" for k in STAT_ENTITIES)
    sql = f"""
    SELECT sm.statistic_id, s.start_ts, s.mean, s.state
    FROM statistics s
    JOIN statistics_meta sm ON sm.id = s.metadata_id
    WHERE sm.statistic_id IN ({ent_list})
    ORDER BY s.start_ts, s.metadata_id;
    """
    out = subprocess.check_output(
        ["mariadb", "-u", "hass", "hass", "--batch", "-e", sql],
        env=env,
        text=True,
    )
    return io.StringIO(out)


def load_hourly(fh, id_map=None):
    hourly = defaultdict(dict)
    reader = csv.DictReader(fh, delimiter="\t")
    for row in reader:
        if "statistic_id" in row:
            name = STAT_ENTITIES.get(row["statistic_id"])
        else:
            name = id_map.get(int(row["metadata_id"]))
        if not name:
            continue
        ts = int(float(row["start_ts"]))
        v = row["state"] if name == "pv_today" else (row["mean"] if row["mean"] != "NULL" else row["state"])
        if v == "NULL" or v == "":
            continue
        hourly[ts][name] = float(v)

    for ts, d in hourly.items():
        dl = datetime.fromtimestamp(ts, tz=TZ)
        du = datetime.fromtimestamp(ts, tz=UTC)
        d["_date"] = dl.date()
        d["_year"] = dl.year
        d["_month"] = dl.month
        d["_doy"] = dl.timetuple().tm_yday
        d["_h"] = du.hour
        if "pv1" in d and "pv2" in d:
            d["pv_w"] = d["pv1"] + d["pv2"]
        elif "solar_power" in d:
            d["pv_w"] = d["solar_power"]
    return hourly


def fit_clear_sky(records):
    by_hr = defaultdict(list)
    for d in records:
        if "pv_w" in d:
            by_hr[d["_h"]].append((d["_doy"], d["pv_w"]))
    table = np.zeros((12, 24))
    for mi, md in enumerate(MID_DOYS):
        for hr in range(4, 20):
            pts = by_hr[hr]
            if not pts:
                continue
            doys = np.array([p[0] for p in pts])
            vals = np.array([p[1] for p in pts])
            cd = np.minimum(np.abs(doys - md), 365 - np.abs(doys - md))
            sel = vals[cd <= 18]
            if len(sel) >= 20:
                table[mi, hr] = np.percentile(sel, 96)
    return table


def interp_cs(table, doy, hr):
    if hr < 4 or hr > 19:
        return 0.0
    if doy < MID_DOYS[0]:
        m0, m1, f = 11, 0, (doy + 365 - MID_DOYS[11]) / (365 - MID_DOYS[11] + MID_DOYS[0])
    elif doy >= MID_DOYS[11]:
        m0, m1, f = 11, 0, (doy - MID_DOYS[11]) / (365 - MID_DOYS[11] + MID_DOYS[0])
    else:
        for i in range(11):
            if MID_DOYS[i] <= doy < MID_DOYS[i + 1]:
                m0, m1, f = i, i + 1, (doy - MID_DOYS[i]) / (MID_DOYS[i + 1] - MID_DOYS[i])
                break
    return float((1.0 - f) * table[m0, hr] + f * table[m1, hr])


def sin_elev(doy, hr, lat_deg=51.0, lon_deg=4.4):
    decl = math.radians(23.44 * math.sin(math.radians(360.0 / 365.0 * (doy - 81))))
    lat = math.radians(lat_deg)
    ha = math.radians(15.0 * (hr + 0.5 + lon_deg / 15.0 - 12.0))
    return max(0.0, math.sin(lat) * math.sin(decl) + math.cos(lat) * math.cos(decl) * math.cos(ha))


def kt_features(h):
    c = float(np.clip(h["cloud"] / 100.0, 0.0, 1.0))
    s = sin_elev(h["_doy"], h["_h"])
    ov = max(0.0, (c - 0.85) / 0.15)
    rain = h.get("rain", 0.0)
    hum = float(np.clip(h.get("humidity", 75.0) / 100.0, 0.2, 1.0))
    temp = (h.get("temp", 12.0) - 12.0) / 15.0
    return np.array([
        1.0,
        c,
        ov,
        ov * (1.0 - s),
        c * s,
        1.0 if rain > 0.05 else 0.0,
        min(rain, 5.0) / 5.0,
        hum,
        temp,
    ])


def fit_kt(records, cs_table, primary_year):
    Xw, ykt, ww = [], [], []
    for d in records:
        if "pv_w" not in d or "cloud" not in d:
            continue
        p = interp_cs(cs_table, d["_doy"], d["_h"])
        if p < 60:
            continue
        Xw.append(kt_features(d))
        ykt.append(min(d["pv_w"] / p, 1.3))
        yr_w = 1.0 if d["_year"] >= primary_year else 0.35
        ww.append(yr_w * (p / 1000.0))
    Xw, ykt, ww = np.array(Xw), np.array(ykt), np.array(ww)
    A = Xw.T @ (ww[:, None] * Xw) + 5.0 * np.eye(Xw.shape[1])
    A[0, 0] -= 5.0
    return np.linalg.solve(A, Xw.T @ (ww * ykt))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--tsv", help="Optional pre-exported stats TSV (with metadata_id or statistic_id)")
    ap.add_argument("--min-year", type=int, default=2024, help="Earliest year for clear-sky envelope (default: 2024)")
    ap.add_argument("--primary-year", type=int, default=2026, help="Primary calibration year for OWM One Call 3.0 & Forecast.Solar")
    args = ap.parse_args()

    default_id_map = {
        1485: "pv_today", 1793: "pv1", 1794: "pv2", 1054: "solar_power",
        195: "fc_now", 248: "cloud", 242: "temp", 246: "humidity", 249: "rain",
    }
    if args.tsv:
        with open(args.tsv) as fh:
            hourly = load_hourly(fh, default_id_map)
    else:
        hourly = load_hourly(query_mariadb())

    recs = [d for d in hourly.values() if d["_year"] >= args.min_year]
    cs_table = fit_clear_sky(recs)

    daily_hrs = defaultdict(list)
    for d in hourly.values():
        daily_hrs[d["_date"]].append(d)

    days_primary = []
    for dt, hrs in sorted(daily_hrs.items()):
        if dt.year < args.primary_year:
            continue
        pvs = [h["pv_today"] for h in hrs if "pv_today" in h]
        fcs = [h["fc_now"] for h in hrs if "fc_now" in h]
        doy = dt.timetuple().tm_yday
        dh = [h for h in hrs if interp_cs(cs_table, doy, h["_h"]) >= 30]
        if not pvs or len(fcs) < 12 or not dh or sum(1 for h in dh if "cloud" in h) < len(dh) * 0.8:
            continue
        fc_d = sum(fcs) / 1000.0
        if fc_d <= 0.1:
            continue
        days_primary.append({
            "date": dt, "month": dt.month, "doy": doy,
            "actual": max(pvs), "fc": fc_d,
            "cs": sum(interp_cs(cs_table, doy, hr) for hr in range(4, 20)) / 1000.0,
            "hrs": dh,
        })

    # Leave-one-month-out CV on primary year(s)
    yt, yfc, yens, months = [], [], [], []
    for tm in range(1, 13):
        te = [d for d in days_primary if d["month"] == tm]
        tr = [d for d in days_primary if d["month"] != tm]
        if not te or not tr:
            continue
        cs_tr = fit_clear_sky([d for d in recs if not (d["_year"] >= args.primary_year and d["_month"] == tm)])
        bw = fit_kt([d for d in recs if not (d["_year"] >= args.primary_year and d["_month"] == tm)], cs_tr, args.primary_year)
        Xfc = np.array([[d["fc"], d["fc"] * math.cos(2 * math.pi * d["doy"] / 365.25), d["fc"] * math.sin(2 * math.pi * d["doy"] / 365.25)] for d in tr])
        bfc = np.linalg.lstsq(Xfc, [d["actual"] for d in tr], rcond=None)[0]
        for d in te:
            r = 2 * math.pi * d["doy"] / 365.25
            fc_c = float(np.clip(d["fc"] * (bfc[0] + bfc[1] * math.cos(r) + bfc[2] * math.sin(r)), 0, d["cs"] * 1.05))
            wp = sum(interp_cs(cs_tr, d["doy"], h["_h"]) * float(np.clip(kt_features(h) @ bw, 0.04, 1.05)) / 1000.0 for h in d["hrs"] if "cloud" in h)
            yt.append(d["actual"])
            yfc.append(d["fc"])
            yens.append(0.35 * fc_c + 0.65 * wp)
            months.append(d["month"])

    yt, yfc, yens, months = np.array(yt), np.array(yfc), np.array(yens), np.array(months)
    print(f"=== LOMO CV ({len(yt)} days, year >= {args.primary_year}) ===")
    for label, mask in [
        ("ALL     ", np.ones(len(yt), dtype=bool)),
        ("Winter  ", np.isin(months, [11, 12, 1, 2])),
        ("Shoulder", np.isin(months, [3, 4, 9, 10])),
        ("Summer  ", np.isin(months, [5, 6, 7, 8])),
    ]:
        a, f, e = yt[mask], yfc[mask], yens[mask]
        r2_f = 1 - np.sum((a - f) ** 2) / np.sum((a - np.mean(a)) ** 2)
        r2_e = 1 - np.sum((a - e) ** 2) / np.sum((a - np.mean(a)) ** 2)
        print(f"  {label} (n={len(a):3d}) | Raw FC: MAE={np.mean(np.abs(a-f)):.2f} R2={r2_f:+.3f} Bias={np.mean(f-a):+.2f} | Ensemble: MAE={np.mean(np.abs(a-e)):.2f} R2={r2_e:+.3f} Bias={np.mean(e-a):+.2f}")

    # Final fit on full dataset
    bw_final = fit_kt(recs, cs_table, args.primary_year)
    Xfc_all = np.array([[d["fc"], d["fc"] * math.cos(2 * math.pi * d["doy"] / 365.25), d["fc"] * math.sin(2 * math.pi * d["doy"] / 365.25)] for d in days_primary])
    bfc_final = np.linalg.lstsq(Xfc_all, [d["actual"] for d in days_primary], rcond=None)[0]

    print("\n=== Nix clearSkyUtcWatts (04..19 UTC) ===")
    mnames = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
    for mi in range(12):
        vals = [int(round(cs_table[mi, hr])) for hr in range(4, 20)]
        print(f"  [ {' '.join(f'{v:4d}' for v in vals)} ] # {mnames[mi]} ({sum(vals)/1000.0:.1f} kWh)")

    print("\n=== Nix ktCoeffs ===")
    knames = ["intercept", "cloud", "overcast85", "overcast85_low_sun", "cloud_sin_e", "rain_flag", "rain_cap5", "humidity", "temp_norm"]
    for n, v in zip(knames, bw_final):
        print(f"  {n} = {v:.4f};")

    print("\n=== Nix fcSeasonal ===")
    print(f"  c0 = {bfc_final[0]:.4f};")
    print(f"  c1 = {bfc_final[1]:.4f};")
    print(f"  c2 = {bfc_final[2]:.4f};")


if __name__ == "__main__":
    main()
