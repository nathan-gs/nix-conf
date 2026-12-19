{ config, lib, pkgs, ha, ... }:

let
  # Calibrated solar production forecast combining:
  #   1. Empirical roof clear-sky envelope P_clear(doy, hour_utc) fitted from
  #      2024-2026 actual PV1 + PV2 hourly output (captures both SSW & WSW
  #      strings, inverter ceiling, and winter afternoon shading notch without
  #      any CET/CEST DST discontinuity).
  #   2. Seasonal weather transmittance kt(cloud, overcast_cliff, solar_elev,
  #      rain, humidity, temp) driven by a 50/50 blend of Met.no (weather.sxw)
  #      and OpenWeatherMap (weather.openweathermap) 48h hourly forecasts.
  #   3. Seasonally de-biased Forecast.Solar (which underestimates ~30-50% in
  #      May-Jul and slightly overestimates in winter).
  #   4. Intraday shrinkage calibration for today's remaining production using
  #      actual PV generated so far today.
  #
  # Reproducible fit & cross-validation: manual/fit-solar-forecast.py
  # Methodology & validation results:    docs/solar-forecast.md
  lastFitted = "2026-12-19";

  # Mid-month day-of-year anchors (Jan 15 .. Dec 15) for circular linear
  # interpolation of the clear-sky envelope.
  clearSkyMidDoys = [ 15 46 74 105 135 166 196 227 258 288 319 349 ];

  # Empirical 96th-percentile roof power (W) by [month 0..11][utc_hour - 4],
  # covering 04:00..19:00 UTC (16 slots), fitted on 2024-2026 actual PV1 + PV2.
  clearSkyUtcWatts = [
    # 04   05   06    07    08    09    10    11    12    13    14    15    16   17   18   19 UTC
    [  0    0    1    49   717  1425  1904  2293  2412  2140  1946   853    46    1    0    0 ] # Jan (13.8 kWh)
    [  0    0   25   545  1303  1895  2397  2774  2960  2796  2408  1741   709   26    1    0 ] # Feb (19.6 kWh)
    [  0   15  205   839  1630  2124  2733  3047  3241  3100  2755  2102  1110  214   13    0 ] # Mar (23.1 kWh)
    [ 18  154  493  1241  1846  2405  2948  3312  3401  3304  2959  2305  1327  388   79   10 ] # Apr (26.2 kWh)
    [ 77  290  605  1303  1831  2416  2948  3288  3361  3272  2910  2362  1466  677  347   66 ] # May (27.2 kWh)
    [ 118 300  628  1290  1844  2441  2891  3069  3339  3208  2958  2437  1710  895  550  177 ] # Jun (27.9 kWh)
    [ 92  300  561  1202  1761  2287  2817  3076  3257  3210  3015  2463  1704  854  549  168 ] # Jul (27.3 kWh)
    [ 30  161  440  1128  1699  2260  2798  3138  3274  3155  2805  2350  1496  589  193   34 ] # Aug (25.6 kWh)
    [  9   70  333  1045  1673  2123  2622  2884  3047  2885  2535  1816  1074  242   31    3 ] # Sep (22.4 kWh)
    [  2   12  212   922  1554  2010  2355  2708  2818  2613  2178  1315   358   26    2    1 ] # Oct (19.1 kWh)
    [  1    1   17   363  1130  1660  2036  2333  2387  2108  1480   479    17    1    1    1 ] # Nov (14.0 kWh)
    [  1    1    2    51   638  1279  1705  1952  2115  1177   917   122     7    1    1    1 ] # Dec (10.0 kWh)
  ];

  # Hourly weather transmittance kt = actual / P_clear coefficients (ridge WLS,
  # 2024 + 2026 hours; exact output of manual/fit-solar-forecast.py).
  ktCoeffs = {
    intercept = 1.1843;
    cloud = -0.2737;
    overcast85 = -0.0309;
    overcast85_low_sun = -0.1914;
    cloud_sin_e = 0.1406;
    rain_flag = -0.1703;
    rain_cap5 = -0.1780;
    humidity = -0.6252;
    temp_norm = 0.0640;
    min_kt = 0.04;
    max_kt = 1.05;
  };

  # Seasonal Forecast.Solar calibration multiplier:
  #   mult(doy) = c0 + c1 * cos(2*pi*doy/365.25) + c2 * sin(2*pi*doy/365.25)
  # (~0.89 in Jan -> ~1.41 in Jul).
  fcSeasonal = {
    c0 = 1.1475;
    c1 = -0.2695;
    c2 = 0.0388;
  };

  # Ensemble blend weights (weather+clear-sky vs seasonally calibrated Forecast.Solar)
  # and empirical P20/P80 day-ahead uncertainty bounds.
  modelParams = {
    w_weather = 0.65;
    w_fc = 0.35;
    intraday_shrink_kwh = 2.5;
    intraday_strength = 0.50;
    intraday_min = 0.40;
    intraday_max = 1.80;
    p20_factor = 0.72;
    p80_factor = 1.22;
    fallback_kt = 0.45;
  };

  # Computed once per trigger inside `actions:` (stored in native dict variable
  # `solar_model` via HA's ScriptVariables render_complex) so every sensor and
  # attribute stays consistent without recomputing the hourly loop per sensor.
  computeSolarModelTemplate = ''
    {%- set mid_doys = ${builtins.toJSON clearSkyMidDoys} -%}
    {%- set cs_table = ${builtins.toJSON clearSkyUtcWatts} -%}
    {%- set kt_c = ${builtins.toJSON ktCoeffs} -%}
    {%- set fc_s = ${builtins.toJSON fcSeasonal} -%}
    {%- set mp = ${builtins.toJSON modelParams} -%}

    {%- set lat_rad = (state_attr('zone.home', 'latitude') | float(51.0)) * pi / 180.0 -%}
    {%- set lon_deg = state_attr('zone.home', 'longitude') | float(4.4) -%}
    {%- set lon_hr = lon_deg / 15.0 -%}

    {%- set now_loc = now() -%}
    {%- set today_str = now_loc.strftime('%Y-%m-%d') -%}
    {%- set tom_loc = now_loc + timedelta(days=1) -%}
    {%- set tom_str = tom_loc.strftime('%Y-%m-%d') -%}
    {%- set today_doy = now_loc.timetuple().tm_yday -%}
    {%- set tom_doy = tom_loc.timetuple().tm_yday -%}
    {%- set now_utc_key = as_timestamp(now_loc) | timestamp_custom('%Y-%m-%dT%H', false) -%}
    {%- set rem_cur_frac = (60 - now_loc.minute) / 60.0 -%}
    {%- set actual_so_far = states('sensor.system_house_pv_pv_today_energy_generation') | float(0.0) -%}

    {#- Extract forecast lists defensively (each provider may fail independently). -#}
    {%- set met_list = fc_met['weather.sxw']['forecast']
        if (fc_met is defined and fc_met is mapping and 'weather.sxw' in fc_met
            and fc_met['weather.sxw'] is mapping and 'forecast' in fc_met['weather.sxw'])
        else [] -%}
    {%- set owm_list = fc_owm['weather.openweathermap']['forecast']
        if (fc_owm is defined and fc_owm is mapping and 'weather.openweathermap' in fc_owm
            and fc_owm['weather.openweathermap'] is mapping and 'forecast' in fc_owm['weather.openweathermap'])
        else [] -%}
    {%- set fs_wh_raw = fc_solar['wh_period']
        if (fc_solar is defined and fc_solar is mapping and 'wh_period' in fc_solar
            and fc_solar['wh_period'] is mapping)
        else (fc_solar['watts']
          if (fc_solar is defined and fc_solar is mapping and 'watts' in fc_solar
              and fc_solar['watts'] is mapping)
          else {}) -%}

    {#- Index Met.no, OWM, and Forecast.Solar hourly entries by UTC key YYYY-MM-DDTHH. -#}
    {%- set wx = namespace(met={}, owm={}, fs={}) -%}
    {%- for f in met_list -%}
      {%- if f.datetime is defined -%}
        {%- set k = as_timestamp(f.datetime) | timestamp_custom('%Y-%m-%dT%H', false) -%}
        {%- set wx.met = dict(wx.met, **{k: f}) -%}
      {%- endif -%}
    {%- endfor -%}
    {%- for f in owm_list -%}
      {%- if f.datetime is defined -%}
        {%- set k = as_timestamp(f.datetime) | timestamp_custom('%Y-%m-%dT%H', false) -%}
        {%- set wx.owm = dict(wx.owm, **{k: f}) -%}
      {%- endif -%}
    {%- endfor -%}
    {%- for slot, val in fs_wh_raw.items() -%}
      {%- set k = as_timestamp(slot) | timestamp_custom('%Y-%m-%dT%H', false) -%}
      {%- set wx.fs = dict(wx.fs, **{k: (val | float(0.0))}) -%}
    {%- endfor -%}

    {#- Evaluate both days: today and tomorrow. -#}
    {%- set days = [
      {'name': 'today', 'date': today_str, 'doy': today_doy, 'fc_daily_entity': 'sensor.energy_production_today'},
      {'name': 'tomorrow', 'date': tom_str, 'doy': tom_doy, 'fc_daily_entity': 'sensor.energy_production_tomorrow'}
    ] -%}
    {%- set out = namespace(days={}) -%}

    {%- for day in days -%}
      {%- set doy = day.doy -%}
      {%- set d_rad = 2.0 * pi * doy / 365.25 -%}
      {%- set fc_mult = fc_s.c0 + fc_s.c1 * cos(d_rad) + fc_s.c2 * sin(d_rad) -%}
      {%- set decl = (23.44 * sin((360.0 / 365.0 * (doy - 81)) * pi / 180.0)) * pi / 180.0 -%}

      {#- Circular linear interpolation between mid-month clear-sky profiles. -#}
      {%- set interp = namespace(m0=11, m1=0, frac=0.0) -%}
      {%- if doy < mid_doys[0] -%}
        {%- set span = (365 - mid_doys[11]) + mid_doys[0] -%}
        {%- set interp.m0 = 11 -%}
        {%- set interp.m1 = 0 -%}
        {%- set interp.frac = (doy + 365 - mid_doys[11]) / span -%}
      {%- elif doy >= mid_doys[11] -%}
        {%- set span = (365 - mid_doys[11]) + mid_doys[0] -%}
        {%- set interp.m0 = 11 -%}
        {%- set interp.m1 = 0 -%}
        {%- set interp.frac = (doy - mid_doys[11]) / span -%}
      {%- else -%}
        {%- for i in range(11) -%}
          {%- if mid_doys[i] <= doy and doy < mid_doys[i + 1] -%}
            {%- set interp.m0 = i -%}
            {%- set interp.m1 = i + 1 -%}
            {%- set interp.frac = (doy - mid_doys[i]) / (mid_doys[i + 1] - mid_doys[i]) -%}
          {%- endif -%}
        {%- endfor -%}
      {%- endif -%}

      {%- set acc = namespace(
        cs_wh=0.0, cs_rem_wh=0.0,
        wx_wh=0.0, wx_cs_cov=0.0, wx_rem_wh=0.0,
        fs_raw_wh=0.0, fs_cal_wh=0.0, fs_cs_cov=0.0,
        ens_wh=0.0,
        rem_wh=0.0, rem_fs_raw_wh=0.0,
        past_fc_cal_wh=0.0,
        cloud_wsum=0.0, cloud_cs_w=0.0, rain_mm=0.0,
        has_met=false, has_owm=false,
        hourly={}, hourly_rem_raw=[], hourly_cs_rem=[]
      ) -%}

      {%- for hi in range(16) -%}
        {%- set hr_utc = hi + 4 -%}
        {%- set cs_w = (1.0 - interp.frac) * cs_table[interp.m0][hi] + interp.frac * cs_table[interp.m1][hi] -%}
        {%- set acc.cs_wh = acc.cs_wh + cs_w -%}
        {%- set key = day.date ~ 'T' ~ ('%02d' % hr_utc) -%}
        {%- set iso_utc = key ~ ':00:00+00:00' -%}

        {#- Blend Met.no + OpenWeatherMap for this UTC hour. -#}
        {%- set m_entry = wx.met.get(key) -%}
        {%- set o_entry = wx.owm.get(key) -%}
        {%- set has_wx = (m_entry is not none) or (o_entry is not none) -%}
        {%- if m_entry is not none %}{%- set acc.has_met = true -%}{% endif -%}
        {%- if o_entry is not none %}{%- set acc.has_owm = true -%}{% endif -%}

        {%- set w_wh = none -%}
        {%- if has_wx and cs_w > 0 -%}
          {%- set cl_vals = [] -%}
          {%- set rn_vals = [] -%}
          {%- set hm_vals = [] -%}
          {%- set tp_vals = [] -%}
          {%- if m_entry is not none -%}
            {%- if m_entry.cloud_coverage is defined and m_entry.cloud_coverage is not none %}{%- set cl_vals = cl_vals + [m_entry.cloud_coverage | float] -%}{% endif -%}
            {%- if m_entry.precipitation is defined and m_entry.precipitation is not none %}{%- set rn_vals = rn_vals + [m_entry.precipitation | float] -%}{% endif -%}
            {%- if m_entry.humidity is defined and m_entry.humidity is not none %}{%- set hm_vals = hm_vals + [m_entry.humidity | float] -%}{% endif -%}
            {%- if m_entry.temperature is defined and m_entry.temperature is not none %}{%- set tp_vals = tp_vals + [m_entry.temperature | float] -%}{% endif -%}
          {%- endif -%}
          {%- if o_entry is not none -%}
            {%- if o_entry.cloud_coverage is defined and o_entry.cloud_coverage is not none %}{%- set cl_vals = cl_vals + [o_entry.cloud_coverage | float] -%}{% endif -%}
            {%- if o_entry.precipitation is defined and o_entry.precipitation is not none %}{%- set rn_vals = rn_vals + [o_entry.precipitation | float] -%}{% endif -%}
            {%- if o_entry.humidity is defined and o_entry.humidity is not none %}{%- set hm_vals = hm_vals + [o_entry.humidity | float] -%}{% endif -%}
            {%- if o_entry.temperature is defined and o_entry.temperature is not none %}{%- set tp_vals = tp_vals + [o_entry.temperature | float] -%}{% endif -%}
          {%- endif -%}

          {%- if (cl_vals | length) > 0 -%}
            {%- set cloud_pct = (cl_vals | sum) / (cl_vals | length) -%}
            {%- set rain_mm = ((rn_vals | sum) / (rn_vals | length)) if (rn_vals | length) > 0 else 0.0 -%}
            {%- set hum_pct = ((hm_vals | sum) / (hm_vals | length)) if (hm_vals | length) > 0 else 75.0 -%}
            {%- set temp_c = ((tp_vals | sum) / (tp_vals | length)) if (tp_vals | length) > 0 else 12.0 -%}

            {%- set c = [0.0, [1.0, cloud_pct / 100.0] | min] | max -%}
            {%- set ov = [0.0, (c - 0.85) / 0.15] | max -%}
            {%- set ha_rad = (15.0 * (hr_utc + 0.5 + lon_hr - 12.0)) * pi / 180.0 -%}
            {%- set sin_e = [0.0, sin(lat_rad) * sin(decl) + cos(lat_rad) * cos(decl) * cos(ha_rad)] | max -%}
            {%- set rain_flag = 1.0 if rain_mm > 0.05 else 0.0 -%}
            {%- set rain_cap = [rain_mm, 5.0] | min / 5.0 -%}
            {%- set hum = [0.2, [1.0, hum_pct / 100.0] | min] | max -%}
            {%- set temp_n = (temp_c - 12.0) / 15.0 -%}

            {%- set kt_raw = kt_c.intercept
                + kt_c.cloud * c
                + kt_c.overcast85 * ov
                + kt_c.overcast85_low_sun * ov * (1.0 - sin_e)
                + kt_c.cloud_sin_e * c * sin_e
                + kt_c.rain_flag * rain_flag
                + kt_c.rain_cap5 * rain_cap
                + kt_c.humidity * hum
                + kt_c.temp_norm * temp_n -%}
            {%- set kt = [kt_c.min_kt, [kt_c.max_kt, kt_raw] | min] | max -%}
            {%- set w_wh = cs_w * kt -%}
            {%- set acc.wx_wh = acc.wx_wh + w_wh -%}
            {%- set acc.wx_cs_cov = acc.wx_cs_cov + cs_w -%}
            {%- if cs_w >= 50 -%}
              {%- set acc.cloud_wsum = acc.cloud_wsum + cloud_pct * cs_w -%}
              {%- set acc.cloud_cs_w = acc.cloud_cs_w + cs_w -%}
              {%- set acc.rain_mm = acc.rain_mm + rain_mm -%}
            {%- endif -%}
          {%- endif -%}
        {%- endif -%}

        {#- Seasonally calibrated Forecast.Solar for this UTC hour. -#}
        {%- set fs_val = wx.fs.get(key) -%}
        {%- set fs_cal_w = none -%}
        {%- if fs_val is not none -%}
          {%- set acc.fs_raw_wh = acc.fs_raw_wh + fs_val -%}
          {%- set fs_cal_w = [0.0, [cs_w * 1.05, fs_val * fc_mult] | min] | max -%}
          {%- set acc.fs_cal_wh = acc.fs_cal_wh + fs_cal_w -%}
          {%- set acc.fs_cs_cov = acc.fs_cs_cov + cs_w -%}
        {%- endif -%}

        {#- Combine available hourly models. -#}
        {%- if w_wh is not none and fs_cal_w is not none -%}
          {%- set ens_w = mp.w_weather * w_wh + mp.w_fc * fs_cal_w -%}
        {%- elif w_wh is not none -%}
          {%- set ens_w = w_wh -%}
        {%- elif fs_cal_w is not none -%}
          {%- set ens_w = fs_cal_w -%}
        {%- else -%}
          {%- set ens_w = cs_w * mp.fallback_kt -%}
        {%- endif -%}
        {%- set ens_w = [0.0, [cs_w * 1.05, ens_w] | min] | max -%}
        {%- set acc.ens_wh = acc.ens_wh + ens_w -%}

        {%- if cs_w >= 10 -%}
          {%- set acc.hourly = dict(acc.hourly, **{iso_utc: (ens_w | round(0) | int)}) -%}
        {%- endif -%}

        {#- Split today into elapsed vs remaining hours for intraday calibration. -#}
        {%- if day.name == 'today' -%}
          {%- set past_ref_w = fs_cal_w if fs_cal_w is not none else ens_w -%}
          {%- if key < now_utc_key -%}
            {%- set acc.past_fc_cal_wh = acc.past_fc_cal_wh + past_ref_w -%}
          {%- elif key == now_utc_key -%}
            {%- set acc.past_fc_cal_wh = acc.past_fc_cal_wh + past_ref_w * (1.0 - rem_cur_frac) -%}
            {%- set acc.rem_wh = acc.rem_wh + ens_w * rem_cur_frac -%}
            {%- set acc.cs_rem_wh = acc.cs_rem_wh + cs_w * rem_cur_frac -%}
            {%- if w_wh is not none %}{%- set acc.wx_rem_wh = acc.wx_rem_wh + w_wh * rem_cur_frac -%}{% endif -%}
            {%- if fs_val is not none %}{%- set acc.rem_fs_raw_wh = acc.rem_fs_raw_wh + fs_val * rem_cur_frac -%}{% endif -%}
            {%- if cs_w >= 10 %}{%- set acc.hourly_rem_raw = acc.hourly_rem_raw + [[iso_utc, ens_w, cs_w]] -%}{% endif -%}
          {%- else -%}
            {%- set acc.rem_wh = acc.rem_wh + ens_w -%}
            {%- set acc.cs_rem_wh = acc.cs_rem_wh + cs_w -%}
            {%- if w_wh is not none %}{%- set acc.wx_rem_wh = acc.wx_rem_wh + w_wh -%}{% endif -%}
            {%- if fs_val is not none %}{%- set acc.rem_fs_raw_wh = acc.rem_fs_raw_wh + fs_val -%}{% endif -%}
            {%- if cs_w >= 10 %}{%- set acc.hourly_rem_raw = acc.hourly_rem_raw + [[iso_utc, ens_w, cs_w]] -%}{% endif -%}
          {%- endif -%}
        {%- endif -%}
      {%- endfor -%}

      {%- set cs_kwh = acc.cs_wh / 1000.0 -%}
      {%- set fc_sensor_kwh = states(day.fc_daily_entity) | float(none) -%}
      {%- set fs_raw_kwh = (acc.fs_raw_wh / 1000.0) if acc.fs_cs_cov > 0 else fc_sensor_kwh -%}
      {%- set fs_cal_kwh = ([0.0, [cs_kwh * 1.05, fs_raw_kwh * fc_mult] | min] | max) if fs_raw_kwh is not none else none -%}
      {%- set wx_kwh = (acc.wx_wh / 1000.0) if acc.wx_cs_cov > 0 else none -%}

      {#- Daily fallback blend when hourly Forecast.Solar was missing while its daily sensor is still alive. -#}
      {%- if acc.fs_cs_cov == 0 and fs_cal_kwh is not none and wx_kwh is not none and acc.wx_cs_cov >= acc.cs_wh * 0.7 -%}
        {%- set base_kwh = mp.w_weather * wx_kwh + mp.w_fc * fs_cal_kwh -%}
      {%- elif acc.fs_cs_cov == 0 and acc.wx_cs_cov == 0 and fs_cal_kwh is not none -%}
        {%- set base_kwh = fs_cal_kwh -%}
      {%- else -%}
        {%- set base_kwh = acc.ens_wh / 1000.0 -%}
      {%- endif -%}
      {%- set base_kwh = [0.0, [cs_kwh * 1.05, base_kwh] | min] | max -%}

      {%- set sources = [] -%}
      {%- if acc.has_met %}{%- set sources = sources + ['met'] -%}{% endif -%}
      {%- if acc.has_owm %}{%- set sources = sources + ['owm'] -%}{% endif -%}
      {%- if acc.fs_cs_cov > 0 or fc_sensor_kwh is not none %}{%- set sources = sources + ['forecast_solar'] -%}{% endif -%}

      {%- set cloud_avg = (acc.cloud_wsum / acc.cloud_cs_w) | round(0) | int if acc.cloud_cs_w > 0 else none -%}

      {%- if day.name == 'today' -%}
        {%- set past_ref_kwh = acc.past_fc_cal_wh / 1000.0 -%}
        {%- set cs_rem_kwh = acc.cs_rem_wh / 1000.0 -%}
        {%- set rem_unadj_kwh = acc.rem_wh / 1000.0 -%}
        {%- set alpha = past_ref_kwh / (past_ref_kwh + mp.intraday_shrink_kwh) if past_ref_kwh > 0 else 0.0 -%}
        {%- set obs_ratio = [mp.intraday_min, [mp.intraday_max, actual_so_far / ([past_ref_kwh, 0.2] | max)] | min] | max if past_ref_kwh > 0 else 1.0 -%}
        {%- set intra_factor = 1.0 + mp.intraday_strength * alpha * (obs_ratio - 1.0) -%}
        {%- set rem_kwh = [0.0, [cs_rem_kwh * 1.05, rem_unadj_kwh * intra_factor] | min] | max -%}
        {%- set today_total_kwh = actual_so_far + rem_kwh -%}
        {%- set fs_rem_raw = (acc.rem_fs_raw_wh / 1000.0) if acc.fs_cs_cov > 0 else (states('sensor.energy_production_today_remaining') | float(none)) -%}
        {%- set wx_rem_kwh = (acc.wx_rem_wh / 1000.0) if acc.wx_cs_cov > 0 else none -%}
        {%- set hrem = namespace(d={}) -%}
        {%- for item in acc.hourly_rem_raw -%}
          {%- set adj_w = [0.0, [item[2] * 1.05, item[1] * intra_factor] | min] | max -%}
          {%- set hrem.d = dict(hrem.d, **{item[0]: (adj_w | round(0) | int)}) -%}
        {%- endfor -%}
        {%- set day_res = {
          'kwh': today_total_kwh | round(2),
          'remaining_kwh': rem_kwh | round(2),
          'remaining_unadjusted_kwh': rem_unadj_kwh | round(2),
          'actual_so_far_kwh': actual_so_far | round(2),
          'intraday_factor': intra_factor | round(3),
          'clear_sky_kwh': cs_kwh | round(2),
          'clear_sky_remaining_kwh': cs_rem_kwh | round(2),
          'weather_remaining_kwh': (wx_rem_kwh | round(2)) if wx_rem_kwh is not none else none,
          'forecast_solar_raw_kwh': (fs_raw_kwh | round(2)) if fs_raw_kwh is not none else none,
          'forecast_solar_raw_remaining_kwh': (fs_rem_raw | round(2)) if fs_rem_raw is not none else none,
          'forecast_solar_calibrated_kwh': (fs_cal_kwh | round(2)) if fs_cal_kwh is not none else none,
          'seasonal_multiplier': fc_mult | round(3),
          'cloud_avg_pct': cloud_avg,
          'rain_mm': acc.rain_mm | round(1),
          'sources': sources,
          'hourly_watts': acc.hourly,
          'hourly_remaining_watts': hrem.d
        } -%}
      {%- else -%}
        {%- set cons_kwh = [0.0, base_kwh * mp.p20_factor] | max -%}
        {%- set opt_kwh = [cs_kwh, base_kwh * mp.p80_factor + 0.3] | min -%}
        {%- set day_res = {
          'kwh': base_kwh | round(2),
          'conservative_kwh': cons_kwh | round(2),
          'optimistic_kwh': opt_kwh | round(2),
          'clear_sky_kwh': cs_kwh | round(2),
          'weather_kwh': (wx_kwh | round(2)) if wx_kwh is not none else none,
          'forecast_solar_raw_kwh': (fs_raw_kwh | round(2)) if fs_raw_kwh is not none else none,
          'forecast_solar_calibrated_kwh': (fs_cal_kwh | round(2)) if fs_cal_kwh is not none else none,
          'seasonal_multiplier': fc_mult | round(3),
          'cloud_avg_pct': cloud_avg,
          'rain_mm': acc.rain_mm | round(1),
          'sources': sources,
          'hourly_watts': acc.hourly
        } -%}
      {%- endif -%}
      {%- set out.days = dict(out.days, **{day.name: day_res}) -%}
    {%- endfor -%}

    {{ out.days }}
  '';
in
{
  services.home-assistant.config = {
    template = [
      {
        triggers = [
          { trigger = "time_pattern"; minutes = "/30"; }
          # Fresh day-ahead calculation 5 minutes before car_charger.plan_tomorrow (21:00).
          { trigger = "time"; at = "20:55:00"; }
          { trigger = "homeassistant"; event = "start"; }
        ];
        actions = [
          # On HA start, give weather & forecast_solar coordinators time to initialize.
          {
            "if" = [
              {
                condition = "template";
                value_template = "{{ trigger.platform == 'homeassistant' }}";
              }
            ];
            "then" = [
              { delay = "00:00:30"; }
            ];
          }
          {
            action = "weather.get_forecasts";
            target.entity_id = "weather.sxw";
            data.type = "hourly";
            response_variable = "fc_met";
            continue_on_error = true;
          }
          {
            action = "weather.get_forecasts";
            target.entity_id = "weather.openweathermap";
            data.type = "hourly";
            response_variable = "fc_owm";
            continue_on_error = true;
          }
          {
            action = "forecast_solar.get_forecast";
            data = {
              config_entry = "{{ config_entry_id('sensor.energy_production_today_remaining') }}";
              resolution = "hourly";
            };
            response_variable = "fc_solar";
            continue_on_error = true;
          }
          {
            variables = {
              solar_model = computeSolarModelTemplate;
            };
          }
        ];
        sensor = [
          {
            name = "solar/forecast/tomorrow";
            unique_id = ha.genId "solar/forecast/tomorrow";
            # No device_class = "energy": HA forbids state_class = "measurement"
            # on SensorDeviceClass.ENERGY, and recording hourly statistics in
            # MariaDB is how we verify forecast accuracy over time.
            unit_of_measurement = "kWh";
            state_class = "measurement";
            icon = "mdi:solar-power";
            state = "{{ solar_model.tomorrow.kwh }}";
            attributes = {
              conservative_kwh = "{{ solar_model.tomorrow.conservative_kwh }}";
              optimistic_kwh = "{{ solar_model.tomorrow.optimistic_kwh }}";
              clear_sky_kwh = "{{ solar_model.tomorrow.clear_sky_kwh }}";
              weather_kwh = "{{ solar_model.tomorrow.weather_kwh }}";
              forecast_solar_raw_kwh = "{{ solar_model.tomorrow.forecast_solar_raw_kwh }}";
              forecast_solar_calibrated_kwh = "{{ solar_model.tomorrow.forecast_solar_calibrated_kwh }}";
              seasonal_multiplier = "{{ solar_model.tomorrow.seasonal_multiplier }}";
              cloud_avg_pct = "{{ solar_model.tomorrow.cloud_avg_pct }}";
              rain_mm = "{{ solar_model.tomorrow.rain_mm }}";
              sources = "{{ solar_model.tomorrow.sources }}";
              hourly_watts = "{{ solar_model.tomorrow.hourly_watts }}";
            };
          }
          {
            name = "solar/forecast/today";
            unique_id = ha.genId "solar/forecast/today";
            unit_of_measurement = "kWh";
            state_class = "measurement";
            icon = "mdi:solar-power";
            state = "{{ solar_model.today.kwh }}";
            attributes = {
              actual_so_far_kwh = "{{ solar_model.today.actual_so_far_kwh }}";
              remaining_kwh = "{{ solar_model.today.remaining_kwh }}";
              intraday_factor = "{{ solar_model.today.intraday_factor }}";
              clear_sky_kwh = "{{ solar_model.today.clear_sky_kwh }}";
              weather_remaining_kwh = "{{ solar_model.today.weather_remaining_kwh }}";
              forecast_solar_raw_kwh = "{{ solar_model.today.forecast_solar_raw_kwh }}";
              forecast_solar_calibrated_kwh = "{{ solar_model.today.forecast_solar_calibrated_kwh }}";
              seasonal_multiplier = "{{ solar_model.today.seasonal_multiplier }}";
              cloud_avg_pct = "{{ solar_model.today.cloud_avg_pct }}";
              rain_mm = "{{ solar_model.today.rain_mm }}";
              sources = "{{ solar_model.today.sources }}";
              hourly_watts = "{{ solar_model.today.hourly_watts }}";
            };
          }
          {
            name = "solar/forecast/today_remaining";
            unique_id = ha.genId "solar/forecast/today_remaining";
            unit_of_measurement = "kWh";
            state_class = "measurement";
            icon = "mdi:solar-power-variant";
            state = "{{ solar_model.today.remaining_kwh }}";
            attributes = {
              unadjusted_kwh = "{{ solar_model.today.remaining_unadjusted_kwh }}";
              intraday_factor = "{{ solar_model.today.intraday_factor }}";
              clear_sky_remaining_kwh = "{{ solar_model.today.clear_sky_remaining_kwh }}";
              forecast_solar_raw_remaining_kwh = "{{ solar_model.today.forecast_solar_raw_remaining_kwh }}";
              sources = "{{ solar_model.today.sources }}";
              hourly_watts = "{{ solar_model.today.hourly_remaining_watts }}";
            };
          }
        ];
      }
    ];

    "automation manual" = [
      # Yearly reminder (Jan 5 at 10:00, once a full calendar year of MariaDB
      # statistics has closed and before spring PV ramps up) to inspect forecast
      # accuracy and re-run manual/fit-solar-forecast.py if coefficients drifted.
      (ha.automation "solar/forecast/yearly_refit_reminder" {
        triggers = [ (ha.trigger.at "10:00:00") ];
        conditions = [
          (ha.condition.template "{{ now().month == 1 and now().day == 5 and (now().date() - strptime('${lastFitted}', '%Y-%m-%d').date()).days >= 300 }}")
        ];
        actions = [
          (ha.action.notify "Solar forecast yearly check" ''
            Last fitted ${lastFitted}. Re-run manual/fit-solar-forecast.py on nhtpc to check CV accuracy and refresh smarthome/energy/solar/forecast.nix if needed.
          '')
          (ha.action.persistent_notification.create "solar_forecast_yearly_refit" "Solar forecast yearly check" ''
            Last fitted **${lastFitted}**. Review forecast accuracy and re-run:
            ```sh
            nix-shell -p "python3.withPackages (ps: [ ps.numpy ])" --run "python3 manual/fit-solar-forecast.py"
            ```
            Update `clearSkyUtcWatts`, `ktCoeffs`, `fcSeasonal`, and `lastFitted` in `smarthome/energy/solar/forecast.nix` if coefficients shifted.
          '')
        ];
      })
    ];
  };
}
