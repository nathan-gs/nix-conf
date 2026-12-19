{ config, lib, pkgs, ha, ... }:

{
  services.home-assistant.config = {

    template = [
      {
        sensor = [
          {
            name = "floor0/living/kiosk/window/brightness_target";
            unique_id = "floor0_living_kiosk_window_brightness_target";
            state = ''
              {% if is_state('binary_sensor.floor0_living_active', 'on') %}
                90
              {% else %}
                5
              {% endif %}
            '';
            icon = "mdi:brightness-6";
            state_class = "measurement";
          }
        ];
      }
    ];

    "automation manual" = [
      (ha.automation "kiosk/brightness.set"
        {
          triggers = [
            (ha.trigger.state "sensor.floor0_living_kiosk_window_brightness_target")
          ];
          actions = [
            (ha.action.set_value "number.freekiosk_55d9f30c940017af_brightness_control"
              "{{ states('sensor.floor0_living_kiosk_window_brightness_target') | int(1) }}")
          ];
        })
    ];

  };
}
