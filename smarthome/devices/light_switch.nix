# Zigbee wall switches that control lights. Z2M exposes them as `switch.*`, and
# smarthome/appliances/lights.nix wraps each channel as a `light.*` template
# entity (replacing Z2M's deprecated `homeassistant.switch.type = "light"`
# override). Single-gang switches omit `_l1`; multi-gang switches declare
# `endpoints = [ "l1" "l2" ]` (stripped before passing to Z2M in zigbee.nix).
map
  (v: v // {
    type = "light_switch";
    homeassistant = { };
  })
  [
    {
      # Niko 552-72201 connectable dimmer — natively exposed by Z2M as a
      # dimmable `light.*` (not a `switch.*`), so lights.nix skips wrapping it.
      zone = "living";
      name = "raam_zuid";
      ieee = "0x287681fffe7146ad";
      floor = "floor0";
      nativeLight = true;
    }
    {
      zone = "wc";
      name = "main";
      ieee = "0xe0798dfffea7b7e2";
      floor = "floor0";
    }
    {
      zone = "badkamer";
      name = "spiegel";
      ieee = "0xe0798dfffea7bc20";
      floor = "floor1";
    }
  ]
++
map
  (v: v // {
    type = "light_switch";
    endpoints = [ "l1" "l2" ];
    homeassistant = { };
  })
  [
    {
      zone = "keuken";
      name = "main";
      ieee = "0x30fb10fffe339081";
      floor = "floor0";
    }
    {
      zone = "badkamer";
      name = "main";
      ieee = "0x30fb10fffe47f573";
      floor = "floor1";
    }
  ]
