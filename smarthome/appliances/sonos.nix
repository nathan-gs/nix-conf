{ config, pkgs, lib, ha, ... }:
{

  services.home-assistant.config = {
    # Automatic Sonos discovery is working; static sonos.media_player.hosts is
    # omitted so offline speakers do not log startup connection warnings.

    # Kitchen One: idle ~4 W (Sonos spec 3.1–4.1 W), playing ~8 W.
    powercalc.sensors = [
      {
        name = "floor0/keuken/sonos";
        unique_id = "floor0_keuken_sonos";
        entity_id = "media_player.floor0_keuken_sonos";
        standby_power = 4;
        fixed.power = ''
          {% if is_state('media_player.floor0_keuken_sonos', 'playing') %}
            8
          {% else %}
            4
          {% endif %}
        '';
      }
    ];
  };

  networking.firewall.allowedTCPPorts = [ 1400 ];

}