{ config, lib, ... }:
let
  # LAN devices whose web UI should also be reachable over WireGuard.
  #
  # *.wg.nathan.gs is a wildcard to nhtpc itself (services/blocky.nix), and
  # WireGuard peers are NAT'd out through nhtpc, so a peer cannot address a
  # device by its LAN name. nhtpc reverse-proxies <name>.wg.nathan.gs to the
  # device's reservation instead. The LAN link stays direct
  # (http://<name>.l.nathan.gs/), so only the .wg. name is served here.
  #
  # Plain HTTP: the device UIs are HTTP-only and have no auth, so the source
  # ACL (nginxLanOnly) is the only gate, same as z2m. Linked from the
  # Maintenance dashboard (smarthome/dashboards/maintenance.yaml).
  proxied = [ "wtw-itho" "smartgatewayp1" "smartgatewaywater" ];

  devices = config.homeNetwork.devices;
  ipOf = name:
    let d = lib.findFirst (d: d.name == name) null devices;
    in if d == null then throw "lan-device-proxy: ${name} is not in home-network.nix" else d.ip;
in
{
  services.nginx.virtualHosts = lib.listToAttrs (map (name:
    lib.nameValuePair "${name}.wg.nathan.gs" {
      extraConfig = config.homeNetwork.nginxLanOnly;
      locations."/" = {
        proxyPass = "http://${ipOf name}";
        proxyWebsockets = true; # the Itho add-on frontend uses a websocket
      };
    }) proxied);
}
