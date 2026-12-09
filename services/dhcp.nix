{ config, pkgs, lib, ... }:
let
  prefixDevices = lib.filter (d: d.macPrefix != null) config.homeNetwork.devices;

  # Nested ifelse(substring(pkt4.mac, 0, N) == 0x..., 'name', ...) so devices
  # whose Wi-Fi driver randomizes trailing MAC bytes on boot resolve to a
  # stable flex-id; everything else evaluates to '' (leaving client-id alone).
  flexIdExpr = lib.foldr (
    d: acc:
    let
      bytes = lib.splitString ":" d.macPrefix;
      len = toString (builtins.length bytes);
      hex = "0x" + lib.toLower (lib.concatStrings bytes);
    in
    "ifelse(substring(pkt4.mac, 0, ${len}) == ${hex}, '${d.name}', ${acc})"
  ) "''" prefixDevices;
in
{
  # DHCP moved off the router (it can't push a DHCP domain-suffix option),
  # onto nhtpc, so LAN clients get "l.nathan.gs" + blocky as DNS automatically.
  # Static reservations (from home-network.nix) keep known devices on fixed
  # addresses; everything else floats in .200-.250.
  #
  # Devices with internet = false get nhtpc (192.168.0.2) as their gateway
  # instead of the Technicolor. Kea merges option-data by option code, so
  # this replaces "routers" only — DNS, domain-name and domain-search still
  # come from the subnet, and every other client still gets 192.168.0.1.
  # nhtpc drops what those hosts try to forward (services/wireguard.nix,
  # networking.nat.extraCommands). That rule is on FORWARD, not INPUT:
  # DHCP to UDP 67, DNS and MQTT to this host are unaffected, and a renew
  # is on-link to 192.168.0.2, so the new gateway cannot black-hole DHCP.
  networking.firewall.allowedUDPPorts = [ 67 ];

  services.kea.dhcp4 = {
    enable = true;
    settings = {
      interfaces-config.interfaces = [ "eno1" ];
      lease-database = {
        type = "memfile";
        persist = true;
        name = "/var/lib/kea/dhcp4.leases";
      };
      valid-lifetime = 43200;
      renew-timer = 10800;
      rebind-timer = 21600;

      host-reservation-identifiers =
        [ "hw-address" ] ++ lib.optional (prefixDevices != [ ]) "flex-id";

      hooks-libraries = lib.optional (prefixDevices != [ ]) {
        library = "${pkgs.kea}/lib/kea/hooks/libdhcp_flex_id.so";
        parameters = {
          identifier-expression = flexIdExpr;
          # Rewrite Option 61 (client-id) during server processing so a rebooted
          # client with newly randomized trailing MAC bytes reuses its existing
          # lease immediately instead of conflicting until valid-lifetime ends.
          replace-client-id = true;
        };
      };

      subnet4 = [
        {
          id = 1;
          subnet = config.homeNetwork.lanSubnet;
          pools = [
            { pool = "192.168.0.200 - 192.168.0.250"; }
          ];
          option-data = [
            { name = "routers"; data = "192.168.0.1"; }
            { name = "domain-name-servers"; data = "192.168.0.2"; }
            { name = "domain-name"; data = "l.nathan.gs"; }
            { name = "domain-search"; data = "l.nathan.gs"; }
          ];
          reservations = map (
            d:
            (if d.macPrefix != null then { flex-id = "'${d.name}'"; } else { hw-address = d.mac; })
            // {
              ip-address = d.ip;
              hostname = d.name;
            }
            // lib.optionalAttrs (!d.internet) {
              option-data = [
                # nhtpc's eno1, same address as domain-name-servers above.
                { name = "routers"; data = "192.168.0.2"; }
              ];
            }
          ) config.homeNetwork.devices;
        }
      ];
    };
  };
}
