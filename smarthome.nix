{ config, pkgs, lib, ... }:
{
  imports = [
    ./smarthome
    ./services/smarthome/mosquitto.nix
    ./services/smarthome/ebusd.nix
    ./services/smarthome/zigbee2mqtt.nix
    ./services/smarthome/home-assistant.nix
  ];
}
