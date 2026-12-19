map
  (v: v // {
    type = "metering_plug";
    homeassistant = {};
    # Reply to Tuya/Nous time-sync requests so plugs stop repeatedly polling.
    time_start = "1970";
    # Collapse back-to-back multi-attribute reports into one MQTT publish
    # while keeping switch state changes immediate.
    debounce = 2;
    debounce_ignore = [ "state" ];
    #homeassistant.child_lock = null;
    #filtered_attributes = [ "child_lock" ];
  })
  [
    {
      zone = "waskot";
      name = "droogkast";
      ieee = "0xa4c138163459950e";
      floor = "floor1";
    }
    {
      zone = "keuken";
      name = "oven";
      ieee = "0xa4c138af63494584";
      floor = "floor0";
    }
    {
      zone = "network";
      name = "server";
      ieee = "0xa4c138ae189cf8bd";
      floor = "system";
    }
    {
      zone = "network";
      name = "router";
      ieee = "0xa4c1389eba708210";
      floor = "system";
    }
    {
      zone = "waskot";
      name = "wasmachine";
      ieee = "0xa4c1383c42598ec3";
      floor = "floor1";
    }
    {
      zone = "bureau";
      name = "pc";
      ieee = "0xa4c138a029d5a884";
      floor = "floor0";
    }
    {
      zone = "badkamer";
      name = "verwarming";
      ieee = "0xa4c138fd75fc9f62";
      floor = "floor1";
    }
    {
      zone = "nikolai";
      name = "verwarming";
      ieee = "0xa4c138ed6a249389";      
      floor = "floor1";
    }
    {
      zone = "bureau";
      name = "verwarming";
      ieee = "0xa4c1388319da7258";
      floor = "floor0";
    }
    {
      zone = "living";
      name = "verwarming";
      ieee = "0xa4c138689a501455";
      floor = "floor0";
    }
    {
      zone = "wtw";
      name = "verwarming";
      ieee = "0xa4c138bd3c10d7c4";
      floor = "system";
    }
    {
      zone = "wtw";
      name = "wtw";
      ieee = "0xa4c1389e32839e0e";
      floor = "system";
    }
    {
      zone = "doorbell";
      name = "doorbell";
      ieee = "0xa4c138fde84ee814";
      floor = "system";
    }
    {
      zone = "nikolai";
      name = "scherm";
      ieee = "0xa4c138947648ed30";
      floor = "floor1";
    }
    {
      zone = "fen";
      name = "deken";
      ieee = "0xa4c138f0231a1d4f";
      floor = "floor1";
    }
    {
      zone = "keuken";
      name = "airfryer";
      ieee = "0xa4c13863b0b63bf6";
      floor = "floor0";
    }
    {
      zone = "basement";
      name = "diepvries";
      ieee = "0xa4c13831f438c2ea";
      floor = "basement";
    }
    {
      zone = "keuken";
      name = "vaatwas";
      ieee = "0xa4c1388c6231c3f0";
      floor = "floor0";
    }
    {
      zone = "keuken";
      name = "mini_garden";
      ieee = "0xa4c1384a53e2023e";
      floor = "floor0";
    }
    {
      zone = "fen";
      name = "airco";
      ieee = "0xa4c1381f8ccf7230";
      floor = "floor1";
    }
  ]

# Devices with issues:
#
# 0xa4c1385317a3b396 incorrect measurement