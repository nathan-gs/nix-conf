{ config, pkgs, lib, ... }:
{
  services.mosquitto = {
    enable = true;
    # Suppress routine connect/disconnect chatter from short-lived *2mqtt
    # mosquitto_pub calls; auth failures, warnings and errors are still logged.
    settings.connection_messages = false;
    listeners = 
    [
      {
        users = {
          homeassistant = {
            acl = ["readwrite #"];
              password = config.secrets.mqtt.users.homeassistant.password;
            };
            zigbee2mqtt = {
              acl = ["readwrite zigbee2mqtt/#" "readwrite homeassistant/#" ];
              password = config.secrets.mqtt.users.zigbee2mqtt.password;
            };
            smartgatewayp1 = {
              acl = ["readwrite dsmr/#"];
              password = config.secrets.mqtt.users.smartgatewayp1.password;
            };
            smartgatewaywater = {
              acl = ["readwrite watermeter/#"];
              password = config.secrets.mqtt.users.smartgatewaywater.password;
            };
            ebus = {
              acl = ["readwrite ebusd/#" "readwrite homeassistant/#" ];
              password = config.secrets.mqtt.users.ebus.password;
            };
            tasmota = {
              acl = ["readwrite tasmota/#"];
              password = config.secrets.mqtt.users.tasmota.password;
            };
            itho = {
              acl = ["readwrite itho/#" "readwrite homeassistant/#" ];
              password = config.secrets.mqtt.users.itho.password;
            };
            sos2mqtt = {
              acl = ["readwrite irceline/#" "readwrite homeassistant/#" ];
              password = config.secrets.mqtt.users.sos2mqtt.password;
            };
            freekiosk = {
              acl = ["readwrite kiosk/#" "readwrite homeassistant/#" ];
              password = config.secrets.mqtt.users.freekiosk.password;
            };
            pylontech2mqtt = {
              acl = ["readwrite pylontech/#"];
              password = config.secrets.mqtt.users.pylontech2mqtt.password;
            };
            # Both nhtpc and nnas publish here; nnas connects over WireGuard.
            # Needs homeassistant/# for the MQTT discovery configs it registers.
            server-health2mqtt = {
              acl = ["readwrite system/network/server/#" "readwrite homeassistant/#" ];
              password = config.secrets.mqtt.users.server-health2mqtt.password;
            };
            # blocky-stats2mqtt on nhtpc: DNS query counts + blocklist state.
            # "system/network/blocky/#" covers the bare topic too (MQTT's "#"
            # matches its own parent level), and leaves room for sub-topics.
            blocky2mqtt = {
              acl = ["readwrite system/network/blocky/#" "readwrite homeassistant/#" ];
              password = config.secrets.mqtt.users.blocky2mqtt.password;
            };
            # wireguard2mqtt on nhtpc: per-peer link state for the VPN hub.
            # Same "#-covers-its-own-parent" trick as blocky above, which is
            # what lets the bare topic and system/network/wireguard/peer/<name>
            # share one rule.
            wireguard2mqtt = {
              acl = ["readwrite system/network/wireguard/#" "readwrite homeassistant/#" ];
              password = config.secrets.mqtt.users.wireguard2mqtt.password;
            };
            # network2mqtt on nhtpc: ping RTT/loss to a few fixed targets.
            network2mqtt = {
              acl = ["readwrite system/network/latency/#" "readwrite homeassistant/#" ];
              password = config.secrets.mqtt.users.network2mqtt.password;
            };
        };
        
        port = 1883;
      }            
    ];
  };
  
  networking.firewall.allowedTCPPorts = [ 1883 ];
}
