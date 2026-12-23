{ config, lib, ... }:
let
  allWgNodes = [ config.homeNetwork.wgHub ] ++ config.homeNetwork.wgPeers;
in
{
  # Single source of truth for the network ranges. Consumed by kea's subnet
  # (services/network/dhcp.nix) and by the nginx source ACLs that keep the
  # internal hostnames off the public internet (services/network/nginx.nix and
  # the individual service modules). Change a range here, not in five places.
  options.homeNetwork.lanSubnet = lib.mkOption {
    type = lib.types.str;
    default = "192.168.0.0/24";
    description = "LAN CIDR (nhtpc's eno1 lives here and serves DHCP on it).";
  };

  options.homeNetwork.wgSubnet = lib.mkOption {
    type = lib.types.str;
    default = "10.73.221.0/24";
    description = "WireGuard CIDR (wg0, hub configured in services/network/wireguard.nix).";
  };

  options.homeNetwork.wgHub = lib.mkOption {
    type = lib.types.submodule {
      options = {
        name = lib.mkOption { type = lib.types.str; };
        ip = lib.mkOption { type = lib.types.str; };
      };
    };
    default = { name = "nhtpc"; ip = "10.73.221.1"; };
    description = "WireGuard hub host and IP on wg0.";
  };

  # Single source of truth for WireGuard peers: consumed by /etc/hosts below,
  # blocky's wg.nathan.gs zone (services/network/blocky.nix), and nhtpc's wg0
  # peer list (services/network/wireguard.nix).
  options.homeNetwork.wgPeers = lib.mkOption {
    type = lib.types.listOf (
      lib.types.submodule {
        options = {
          name = lib.mkOption {
            type = lib.types.str;
            description = "Peer name (matches config.secrets.wireguard.<name> and <name>.wg).";
          };
          ip = lib.mkOption {
            type = lib.types.str;
            description = "Peer IPv4 address on wg0.";
          };
        };
      }
    );
    default = [
      { name = "nnas"; ip = "10.73.221.2"; }
      { name = "nphone"; ip = "10.73.221.10"; }
      { name = "nlaptop"; ip = "10.73.221.11"; }
      { name = "fphone"; ip = "10.73.221.12"; }
      { name = "ntab"; ip = "10.73.221.13"; }
    ];
    description = "WireGuard client/site-to-site peers on wg0.";
  };

  options.homeNetwork.wgHosts = lib.mkOption {
    type = lib.types.attrsOf lib.types.str;
    readOnly = true;
    description = "Map of WireGuard node name -> IPv4 address (hub + all peers).";
  };

  options.homeNetwork.trustedSources = lib.mkOption {
    type = lib.types.listOf lib.types.str;
    description = ''
      Source ranges nginx treats as internal. Anything under l.nathan.gs or
      wg.nathan.gs is only served to these — see services/network/nginx.nix.
    '';
  };

  # nginx access rules built from trustedSources, so a vhost restriction can
  # never drift from the ranges above. Use in a vhost's extraConfig, but only
  # on vhosts that serve no public name.
  options.homeNetwork.nginxLanOnly = lib.mkOption {
    type = lib.types.lines;
    readOnly = true;
    description = "nginx snippet restricting an entire vhost to trustedSources.";
  };

  # Single source of truth for known LAN devices: MAC -> IP (for kea's DHCP
  # reservations, services/network/dhcp.nix), DNS name/aliases under
  # l.nathan.gs (services/network/blocky.nix), and whether the device gets
  # internet access at all (also services/network/blocky.nix). Add a device
  # once here instead of editing multiple files.
  options.homeNetwork.devices = lib.mkOption {
    type = lib.types.listOf (
      lib.types.submodule {
        options = {
          name = lib.mkOption {
            type = lib.types.str;
            description = "Hostname under l.nathan.gs and kea's DHCP hostname.";
          };
          mac = lib.mkOption {
            type = lib.types.nullOr lib.types.str;
            default = null;
          };
          macPrefix = lib.mkOption {
            type = lib.types.nullOr lib.types.str;
            default = null;
            description = ''
              Colon-separated leading MAC bytes (e.g. "88:00:33:77") for devices
              whose Wi-Fi chip synthesizes random trailing bytes on every boot.
              Matched via kea's flex_id hook (with replace-client-id) so both
              the reservation and active lease stick across reboots.
            '';
          };
          ip = lib.mkOption { type = lib.types.str; };
          aliases = lib.mkOption {
            type = lib.types.listOf lib.types.str;
            default = [ ];
            description = "Extra hostnames under l.nathan.gs pointing at the same IP.";
          };
          internet = lib.mkOption {
            type = lib.types.bool;
            default = true;
            description = ''
              Whether this device may reach the internet.
              false hands it nhtpc as its DHCP gateway (services/network/dhcp.nix);
              nhtpc drops forwarded traffic from the LAN, and blocky still
              answers only l.nathan.gs for it. On-link traffic to nhtpc
              (MQTT, Home Assistant, ebusd) is unaffected. A device that
              ignores the gateway and sends to the router directly still
              gets out — this is not a separate layer 2.
            '';
          };
        };
      }
    );
    default = [ ];
  };

  config = {
    homeNetwork.wgHosts = lib.listToAttrs (map (n: lib.nameValuePair n.name n.ip) allWgNodes);

    # Populate /etc/hosts with <node>.wg entries on every host.
    networking.hosts = lib.listToAttrs (
      map (n: lib.nameValuePair n.ip [ "${n.name}.wg" ]) allWgNodes
    );

    homeNetwork.trustedSources = lib.mkDefault [
      config.homeNetwork.lanSubnet
      config.homeNetwork.wgSubnet
      "127.0.0.1"
    ];

    homeNetwork.nginxLanOnly =
      lib.concatMapStringsSep "\n" (r: "allow ${r};") config.homeNetwork.trustedSources
      + "\ndeny all;";

    homeNetwork.devices = [
      # Gateway. Not a DHCP client (it is the router option handed out by
      # kea), so the reservation is inert — listed for router.l.nathan.gs.
      # MAC is the Technicolor's LAN address (locally administered), read
      # from the neighbor table. fritz.box still points here too, via the
      # separate override in services/network/blocky.nix.
      { name = "router"; mac = "02:10:18:ec:68:54"; ip = "192.168.0.1"; }

      # Local important stuff: .2-.20
      # Reservation is inert (nhtpc's eno1 is statically configured, never a
      # DHCP client) — listed for the DNS aliases. Bare "nhtpc" (no suffix,
      # for clients that skip domain-search) is a separate customDNS mapping
      # in services/network/blocky.nix.
      {
        name = "nhtpc";
        mac = "70:85:c2:7a:99:94";
        ip = "192.168.0.2";
        aliases = [ "mqtt" "photoprism" "ha" "dns" "read" "m" "z2m" "t3-nhtpc" "t3-ndesk" ];
      }
      { name = "printer"; mac = "dc:a2:66:24:87:0c"; ip = "192.168.0.3"; }
      # Pinned to its original FritzBox-known IP (not the tidy range) —
      # testing the theory that FRITZ!OS keeps a persistent MAC<->IP binding
      # independent of its own DHCP server and refuses ARP to a MAC claiming
      # a different IP than what it remembers.
      { name = "ndesk"; mac = "d8:bb:c1:17:75:ec"; ip = "192.168.0.4"; }
      { name = "fritz-repeater"; mac = "4e:5d:35:81:90:ef"; ip = "192.168.0.5"; }

      # Smarthome sensors/gateways/appliances: .30-.69
      { name = "smartgatewayp1"; mac = "30:c6:f7:29:f4:54"; ip = "192.168.0.30"; internet = false; }
      { name = "smartgatewaywater"; mac = "ec:62:60:a7:20:94"; ip = "192.168.0.31"; internet = false; }
      { name = "wtw-itho"; mac = "b0:b2:1c:91:23:c4"; ip = "192.168.0.32"; }
      { name = "bluetooth-proxy-boven"; mac = "e4:b0:63:41:0c:28"; ip = "192.168.0.33"; internet = false; }
      { name = "ebus"; mac = "70:04:1d:00:4c:f8"; ip = "192.168.0.34"; internet = false; }
      { name = "car-charger"; mac = "f8:17:2d:cc:3a:95"; ip = "192.168.0.35"; internet = false; }
      { name = "robotic-mower"; mac = "94:e6:86:59:c9:78"; ip = "192.168.0.36"; }
      { name = "wasmachine"; mac = "44:3e:07:05:51:4d"; ip = "192.168.0.37"; }
      { name = "dishwasher"; mac = "34:ab:95:f0:65:58"; ip = "192.168.0.38"; }
      # SwitchBot hub + relay for the same physical robot vacuum.
      { name = "switchbot-robot-k10"; mac = "ec:31:4a:05:55:e9"; ip = "192.168.0.39"; }
      { name = "vacuum"; mac = "88:57:1d:cb:18:fb"; ip = "192.168.0.40"; }
      # AIC8800 SDIO Wi-Fi has no burned-in MAC and synthesizes random trailing
      # bytes (88:00:33:77:xx:xx) on every boot, so match the 4-byte prefix.
      { name = "fotokader"; macPrefix = "88:00:33:77"; ip = "192.168.0.41"; }

      # Media: .70-.79
      { name = "sonos-tv"; mac = "48:a6:b8:32:27:b5"; ip = "192.168.0.70"; }
      { name = "sonos-keuken"; mac = "34:7e:5c:f2:e5:b0"; ip = "192.168.0.71"; }
      { name = "sonos-3"; mac = "54:2a:1b:c3:02:66"; ip = "192.168.0.72"; }
      { name = "sonos-4"; mac = "48:a6:b8:ad:2a:b2"; ip = "192.168.0.73"; }
      { name = "appletv-woonkamer"; mac = "6c:4a:85:0c:1e:22"; ip = "192.168.0.74"; }
      { name = "fen-firetv"; mac = "88:29:bf:15:11:40"; ip = "192.168.0.75"; }
      { name = "fen-xgimi"; mac = "4c:24:ce:8c:13:f6"; ip = "192.168.0.76"; }

      # Computers: .100-.119
      # Femke's laptop; HA pings it (ping config entry, host "flaptop") to mark
      # the living room in use on weekdays.
      { name = "flaptop"; mac = "74:04:f1:48:e7:57"; ip = "192.168.0.100"; }
    ];

    assertions = map (d: {
      assertion = (d.mac != null) != (d.macPrefix != null);
      message = "homeNetwork.devices '${d.name}': set exactly one of mac or macPrefix.";
    }) config.homeNetwork.devices;
  };
}
