{ config, pkgs, lib, ... }:
let
  mqtt = import ../../lib/mqtt-discovery.nix { inherit lib pkgs; };
  cfg = config.wireguard2mqtt;

  script = ../../ext/wireguard2mqtt.sh;

  # Peers come from the interface's own definition, so the hub's peer list is
  # declared once (in modules/home-network.nix) and adding a peer needs no
  # change here, in the script, or on the dashboard.
  wgPeers = config.networking.wireguard.interfaces.${cfg.interface}.peers;

  # pubkey<TAB>name<TAB>alwaysOn. Public keys are only used to join the live
  # `wg show` dump to a configured name, and are never published to MQTT.
  peersFile = pkgs.writeText "wireguard2mqtt-peers" (
    lib.concatMapStrings
      (p: "${p.publicKey}\t${p.name}\t${if lib.elem p.name cfg.alwaysOnPeers then "1" else "0"}\n")
      wgPeers
  );

  ifaceDevice = {
    identifiers = [ "wireguard" ];
    name = "WireGuard";
    manufacturer = "nathan.gs";
    model = "VPN hub";
  };

  # Each peer is a child device of the hub, the same way server-health2mqtt
  # makes every physical disk a child of its host.
  peerDevice = name: {
    identifiers = [ "wireguard-peer-${name}" ];
    name = "WireGuard ${name}";
    manufacturer = "nathan.gs";
    model = "VPN peer";
    via_device = "wireguard";
  };

  mkEntity = args: mqtt.mkEntity ({ expireAfter = cfg.expireSeconds; } // args);

  peerTopic = name: "${cfg.topic}/peer/${name}";

  # No entity is created for a value a peer may never have (handshake/endpoint
  # ride along as attributes of the connectivity sensor). Exception: members of
  # alwaysOnPeers get a first-class `handshake` entity.
  peerEntities = peer:
    let
      t = peerTopic peer.name;
      d = peerDevice peer.name;
      alwaysOn = lib.elem peer.name cfg.alwaysOnPeers;
      e = args: mkEntity ({ topic = t; device = d; } // args);
    in
    [
      (e {
        component = "binary_sensor";
        key = "online";
        label = "Connected";
        valueTemplate = "{{ 'ON' if value_json.online else 'OFF' }}";
        extra = {
          device_class = "connectivity";
          payload_on = "ON";
          payload_off = "OFF";
          json_attributes_topic = t;
        };
      })
      # Published in GB rather than bytes; keys are `rx`/`tx` rather than
      # `rx_bytes`/`tx_bytes` because HA pins the original unit in the registry.
      (e {
        key = "rx";
        label = "Received";
        valueTemplate = "{{ (value_json.rx_bytes | float(0) / 1000000000) | round(3) }}";
        extra = {
          device_class = "data_size";
          unit_of_measurement = "GB";
          suggested_display_precision = 2;
          state_class = "total_increasing";
          icon = "mdi:download";
        };
      })
      (e {
        key = "tx";
        label = "Sent";
        valueTemplate = "{{ (value_json.tx_bytes | float(0) / 1000000000) | round(3) }}";
        extra = {
          device_class = "data_size";
          unit_of_measurement = "GB";
          suggested_display_precision = 2;
          state_class = "total_increasing";
          icon = "mdi:upload";
        };
      })
    ]
    ++ lib.optional alwaysOn (e {
      key = "handshake";
      label = "Last handshake";
      nullable = true;
      extra = {
        device_class = "timestamp";
        icon = "mdi:handshake";
      };
    });

  ifaceEntities =
    let e = args: mkEntity ({ topic = cfg.topic; device = ifaceDevice; } // args);
    in
    [
      (e {
        key = "peers_online";
        label = "Peers online";
        extra = {
          state_class = "measurement";
          unit_of_measurement = "peers";
          icon = "mdi:lan-connect";
        };
      })
      (e {
        key = "peers_total";
        label = "Peers configured";
        extra = {
          state_class = "measurement";
          unit_of_measurement = "peers";
          icon = "mdi:account-multiple";
        };
      })
      (mqtt.mkProblem {
        topic = cfg.topic;
        device = ifaceDevice;
        expireAfter = cfg.expireSeconds;
      })
    ];

  discoveryFile = pkgs.writeText "wireguard2mqtt-discovery.json"
    (builtins.toJSON (ifaceEntities ++ lib.concatMap peerEntities wgPeers));

  mkUnit = { description, mode, quiet ? false }: mqtt.mkUnit {
    inherit description mode quiet script;
    path = [
      pkgs.bash
      pkgs.coreutils
      pkgs.gawk
      pkgs.gnugrep
      pkgs.jq
      pkgs.mosquitto
      pkgs.wireguard-tools
    ];
    environment = {
      MQTT_LIB = "${../../ext/mqtt-lib.sh}";
      WG_IFACE = cfg.interface;
      WG_TOPIC = cfg.topic;
      WG_BROKER = cfg.broker;
      WG_PORT = toString cfg.port;
      WG_MQTT_USER = cfg.user;
      WG_MQTT_PASS = cfg.password;
      WG_PEERS_FILE = "${peersFile}";
      WG_DISCOVERY_FILE = "${discoveryFile}";
      WG_HANDSHAKE_MAX_AGE = toString cfg.handshakeMaxAgeSeconds;
    };
    extraServiceConfig = {
      # `wg show` needs CAP_NET_ADMIN; nothing else does.
      CapabilityBoundingSet = [ "CAP_NET_ADMIN" ];
      ProtectSystem = "strict";
      ProtectKernelModules = true;
      ProtectControlGroups = true;
      MemoryDenyWriteExecute = true;
    };
  };
in
{
  options.wireguard2mqtt = with lib; {
    enable = mkEnableOption "publishing WireGuard peer state to MQTT for Home Assistant";

    interface = mkOption {
      type = types.str;
      default = "wg0";
      description = "WireGuard interface to report on; its peer list drives the entities.";
    };

    topic = mkOption {
      type = types.str;
      default = "system/network/wireguard";
      description = "Base topic. Peers publish under <topic>/peer/<name>.";
    };

    broker = mkOption { type = types.str; default = "localhost"; };
    port = mkOption { type = types.port; default = 1883; };
    user = mkOption { type = types.str; default = "wireguard2mqtt"; };
    password = mkOption {
      type = types.str;
      description = "Broker password; set from config.secrets.mqtt.users.";
    };

    alwaysOnPeers = mkOption {
      type = types.listOf types.str;
      default = [ ];
      example = [ "nnas" ];
      description = "Peers expected to be connected at all times — only these can raise a problem.";
    };

    handshakeMaxAgeSeconds = mkOption {
      type = types.int;
      default = 900;
      description = "A peer counts as connected if it handshaked within this window.";
    };

    interval = mkOption {
      type = types.str;
      default = "5min";
      description = "How often to publish. Reads only the kernel — no disk IO.";
    };

    expireSeconds = mkOption {
      type = types.int;
      default = 3 * 300;
      description = "Entities go unavailable after ~3 missed runs.";
    };
  };

  config = lib.mkIf cfg.enable {
    systemd.services.wireguard2mqtt = lib.recursiveUpdate
      (mkUnit {
        description = "wireguard2mqtt: peer state to MQTT";
        mode = "state";
        quiet = true;
      })
      {
        after = [ "wireguard-${cfg.interface}.service" "mosquitto.service" ];
      };

    systemd.timers.wireguard2mqtt = {
      description = "wireguard2mqtt: peer state timer";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "3min";
        OnUnitActiveSec = cfg.interval;
        AccuracySec = "30s";
        Persistent = false;
      };
    };

    systemd.services.wireguard2mqtt-discovery = mqtt.mkDiscoveryService {
      inherit mkUnit;
      name = "wireguard2mqtt";
    };

    systemd.services.wireguard2mqtt-purge = mqtt.mkPurgeService {
      inherit mkUnit;
      name = "wireguard2mqtt";
    };
  };
}
