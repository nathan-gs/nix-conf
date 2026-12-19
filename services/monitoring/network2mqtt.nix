# network2mqtt — network-path measurements into Home Assistant over MQTT. Today
# that is one thing: a few pings a minute to fixed targets, under
# system/network/latency.
{ config, pkgs, lib, ... }:
let
  mqtt = import ../../lib/mqtt-discovery.nix { inherit lib pkgs; };
  cfg = config.network2mqtt;

  script = ../../ext/network2mqtt.sh;

  # name<TAB>host<TAB>alert
  targetsFile = pkgs.writeText "network2mqtt-targets" (
    lib.concatMapStrings
      (t: "${t.name}\t${t.host}\t${if t.alert then "1" else "0"}\n")
      cfg.targets
  );

  hubDevice = {
    identifiers = [ "latency" ];
    name = "Latency";
    manufacturer = "nathan.gs";
    model = "ping probe";
  };

  targetDevice = t: {
    identifiers = [ "latency-target-${t.name}" ];
    name = "Latency ${t.name}";
    manufacturer = "nathan.gs";
    model = t.host;
    via_device = "latency";
  };

  mkEntity = args: mqtt.mkEntity ({ expireAfter = cfg.expireSeconds; } // args);

  # Three per target: reachable, loss and average RTT. min/max/jitter ride
  # along as attributes of the connectivity sensor.
  targetEntities = t:
    let
      topic = "${cfg.topic}/target/${t.name}";
      e = args: mkEntity ({ inherit topic; device = targetDevice t; } // args);
    in
    [
      (e {
        component = "binary_sensor";
        key = "reachable";
        label = "Reachable";
        valueTemplate = "{{ 'ON' if value_json.reachable else 'OFF' }}";
        extra = {
          device_class = "connectivity";
          payload_on = "ON";
          payload_off = "OFF";
          json_attributes_topic = topic;
        };
      })
      (e {
        key = "rtt";
        label = "Latency";
        nullable = true;
        extra = {
          device_class = "duration";
          unit_of_measurement = "ms";
          state_class = "measurement";
          suggested_display_precision = 1;
          icon = "mdi:timer-outline";
        };
      })
      (e {
        key = "loss";
        label = "Packet loss";
        extra = {
          unit_of_measurement = "%";
          state_class = "measurement";
          icon = "mdi:package-variant-remove";
        };
      })
    ];

  hubEntities =
    let e = args: mkEntity ({ topic = cfg.topic; device = hubDevice; } // args);
    in
    [
      (e {
        key = "targets_reachable";
        label = "Targets reachable";
        extra = {
          state_class = "measurement";
          unit_of_measurement = "targets";
          icon = "mdi:lan-connect";
        };
      })
      (mqtt.mkProblem {
        topic = cfg.topic;
        device = hubDevice;
        expireAfter = cfg.expireSeconds;
      })
    ];

  discoveryFile = pkgs.writeText "network2mqtt-discovery.json"
    (builtins.toJSON (hubEntities ++ lib.concatMap targetEntities cfg.targets));

  mkUnit = { description, mode, quiet ? false }: mqtt.mkUnit {
    inherit description mode quiet script;
    timeoutStartSec = "1min";
    path = [ pkgs.bash pkgs.coreutils pkgs.gnused pkgs.jq pkgs.mosquitto pkgs.iputils ];
    environment = {
      MQTT_LIB = "${../../ext/mqtt-lib.sh}";
      N2M_TOPIC = cfg.topic;
      N2M_BROKER = cfg.broker;
      N2M_PORT = toString cfg.port;
      N2M_MQTT_USER = cfg.user;
      N2M_MQTT_PASS = cfg.password;
      N2M_TARGETS_FILE = "${targetsFile}";
      N2M_DISCOVERY_FILE = "${discoveryFile}";
      N2M_COUNT = toString cfg.count;
      N2M_PING_INTERVAL = cfg.pingInterval;
      N2M_LOSS_PROBLEM_PCT = toString cfg.lossProblemPct;
      N2M_RTT_PROBLEM_MS = toString cfg.rttProblemMs;
    };
    extraServiceConfig = {
      # ping opens a raw ICMP socket (CAP_NET_RAW); nothing else needs a cap.
      CapabilityBoundingSet = [ "CAP_NET_RAW" ];
      ProtectSystem = "strict";
      ProtectKernelModules = true;
      ProtectControlGroups = true;
      MemoryDenyWriteExecute = true;
    };
  };
in
{
  options.network2mqtt = with lib; {
    enable = mkEnableOption "publishing ping latency and loss to MQTT for Home Assistant";

    targets = mkOption {
      type = types.listOf (types.submodule {
        options = {
          name = mkOption {
            type = types.str;
            description = "Short name; becomes part of the topic and entity ids.";
          };
          host = mkOption {
            type = types.str;
            description = "IP or hostname to ping.";
          };
          alert = mkOption {
            type = types.bool;
            default = true;
            description = ''
              Whether this target may raise a problem. Set false for a hop that
              is only there for comparison — routers deprioritise ICMP and may
              drop it under load without anything being wrong.
            '';
          };
        };
      });
      default = [ ];
      description = "What to ping. Adding one needs no change to the script or the dashboard.";
    };

    topic = mkOption {
      type = types.str;
      default = "system/network/latency";
      description = "Base topic. Targets publish under <topic>/target/<name>.";
    };

    broker = mkOption { type = types.str; default = "localhost"; };
    port = mkOption { type = types.port; default = 1883; };
    user = mkOption { type = types.str; default = "network2mqtt"; };
    password = mkOption {
      type = types.str;
      description = "Broker password; set from config.secrets.mqtt.users.";
    };

    count = mkOption {
      type = types.int;
      default = 10;
      description = "Pings per target per run.";
    };

    pingInterval = mkOption {
      type = types.str;
      default = "0.2";
      description = "Seconds between pings to one target; a run takes about count × this.";
    };

    lossProblemPct = mkOption {
      type = types.int;
      default = 20;
      description = "Loss in one run at or above which an alerting target is a problem.";
    };

    rttProblemMs = mkOption {
      type = types.int;
      default = 100;
      description = "Average RTT in one run at or above which an alerting target is a problem.";
    };

    interval = mkOption {
      type = types.str;
      default = "1min";
      description = "How often to probe.";
    };

    expireSeconds = mkOption {
      type = types.int;
      default = 3 * 60;
      description = "Entities go unavailable after ~3 missed runs.";
    };
  };

  config = lib.mkMerge [
    {
      network2mqtt = {
        enable = lib.mkDefault true;
        password = lib.mkDefault config.secrets.mqtt.users.network2mqtt.password;
        targets = lib.mkDefault [
          { name = "cloudflare"; host = "1.1.1.1"; }
          { name = "google"; host = "8.8.8.8"; }
          { name = "quad9"; host = "9.9.9.9"; }
          { name = "dns4eu"; host = "86.54.11.100"; }
          { name = "opendns"; host = "208.67.222.222"; }
          { name = "adguard"; host = "94.140.14.14"; }
          { name = "orange"; host = "212.224.255.253"; }
          { name = "gateway"; host = "94.110.32.1"; alert = false; }
          { name = "nnas"; host = "nnas.wg"; }
        ];
      };
    }
    (lib.mkIf cfg.enable {
      systemd.services.network2mqtt = lib.recursiveUpdate
        (mkUnit {
          description = "network2mqtt: ping probe to MQTT";
          mode = "probe";
          quiet = true;
        })
        {
          after = [ "network-online.target" "mosquitto.service" ];
          wants = [ "network-online.target" ];
        };

      systemd.timers.network2mqtt = {
        description = "network2mqtt: ping probe timer";
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnBootSec = "2min";
          OnUnitActiveSec = cfg.interval;
          AccuracySec = "10s";
          Persistent = false;
        };
      };

      systemd.services.network2mqtt-discovery = mqtt.mkDiscoveryService {
        inherit mkUnit;
        name = "network2mqtt";
      };

      systemd.services.network2mqtt-purge = mqtt.mkPurgeService {
        inherit mkUnit;
        name = "network2mqtt";
      };
    })
  ];
}
