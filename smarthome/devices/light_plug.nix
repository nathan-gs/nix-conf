# Zigbee plugs that control lights. Z2M exposes them as `switch.*`, and
# smarthome/appliances/lights.nix wraps each one as a `light.*` template entity
# (replacing Z2M's deprecated `homeassistant.switch.type = "light"` override).
map
  (v: v // {
    type = "light_plug";
    homeassistant = { };
  })
  [
    {
      zone = "keuken";
      name = "aanrecht";
      ieee = "0x0c4314fffee9dcd3";
      floor = "floor0";
    }
    {
      zone = "living";
      name = "kerstboom";
      ieee = "0x50325ffffe5ebbec";
      floor = "floor0";
    }
    {
      zone = "voordeur";
      name = "cirkel";
      ieee = "0xa4c138a92f204b18";
      floor = "garden";
      # Nous A1Z (Tuya-based): answer time-sync requests & collapse burst reports.
      time_start = "1970";
      debounce = 2;
      debounce_ignore = [ "state" ];
    }
  ]
