# latency2mqtt — a few pings a minute to fixed targets, into Home Assistant over
# MQTT. Added to watch a flaky cable node: the modem's DOCSIS counters say how
# the line looks, this says how it *feels*, and the two together tell a bad
# node apart from a bad modem or a bad upstream.
#
# Same shape as wireguard2mqtt and blocky-stats2mqtt: retained records, MQTT
# discovery generated here from the target list, problems judged on the host.
# Kept deliberately light — this runs every minute, so it keeps no local state,
# logs nothing on success, and publishes three entities per target.
#
# Why not HA's own `ping` integration: since 2024 it is a UI config entry only,
# so it cannot live in this repo; its latency is an attribute of a binary
# sensor, so graphing it needs template sensors anyway; and its interval is
# fixed at 5 minutes with no loss figure, which is too coarse for an
# intermittent fault.
{ config, pkgs, lib, ... }:
let
  cfg = config.latency2mqtt;

  script = ../ext/latency2mqtt.sh;

  # name<TAB>host<TAB>alert
  targetsFile = pkgs.writeText "latency2mqtt-targets" (
    lib.concatMapStrings
      (t: "${t.name}\t${t.host}\t${if t.alert then "1" else "0"}\n")
      cfg.targets
  );

  genId = id: lib.toLower (builtins.replaceStrings [ "/" "." " " "-" ] [ "_" "_" "_" "_" ] id);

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

  # entity_id comes from default_entity_id, which HA honours only when the
  # entity is created — renaming a target or a key means latency2mqtt-purge
  # then -discovery, not just a switch.
  mkEntity =
    { component ? "sensor"
    , topic
    , device
    , key
    , label
    , valueTemplate ? "{{ value_json.${key} }}"
    , nullable ? false
    , extra ? { }
    }:
    let id = genId "${topic}.${key}";
    in {
      topic = "homeassistant/${component}/${id}/config";
      payload = {
        inherit device;
        name = label;
        unique_id = id;
        default_entity_id = "${component}.${id}";
        state_topic = topic;
        value_template = valueTemplate;
        expire_after = cfg.expireSeconds;
      }
      // lib.optionalAttrs nullable {
        availability_topic = topic;
        availability_template =
          "{{ 'online' if value_json.${key} is defined and value_json.${key} is not none else 'offline' }}";
      }
      // extra;
    };

  # Three per target: reachable, loss and average RTT. min/max/jitter ride
  # along as attributes of the connectivity sensor — one glance away, without
  # three more entities per target to keep an eye on. `loss` is never null (a
  # dead target truthfully has 100% loss), so it is the entity that can safely
  # be graphed across an outage; `rtt` is null while nothing answers and goes
  # unavailable for that stretch, which is the honest answer.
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
      # Only targets with `alert = true` can set this — see the script.
      (e {
        component = "binary_sensor";
        key = "problem";
        label = "Problem";
        valueTemplate = "{{ 'ON' if value_json.problem_count | int(0) > 0 else 'OFF' }}";
        extra = {
          device_class = "problem";
          payload_on = "ON";
          payload_off = "OFF";
          json_attributes_topic = cfg.topic;
        };
      })
    ];

  discoveryFile = pkgs.writeText "latency2mqtt-discovery.json"
    (builtins.toJSON (hubEntities ++ lib.concatMap targetEntities cfg.targets));

  mkUnit = { description, mode, quiet ? false }: {
    inherit description;
    path = [ pkgs.bash pkgs.coreutils pkgs.gnused pkgs.jq pkgs.mosquitto pkgs.iputils ];
    environment = {
      LT_TOPIC = cfg.topic;
      LT_BROKER = cfg.broker;
      LT_PORT = toString cfg.port;
      LT_MQTT_USER = cfg.user;
      LT_MQTT_PASS = cfg.password;
      LT_TARGETS_FILE = "${targetsFile}";
      LT_DISCOVERY_FILE = "${discoveryFile}";
      LT_COUNT = toString cfg.count;
      LT_PING_INTERVAL = cfg.pingInterval;
      LT_LOSS_PROBLEM_PCT = toString cfg.lossProblemPct;
      LT_RTT_PROBLEM_MS = toString cfg.rttProblemMs;
    };
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${pkgs.bash}/bin/bash ${script} ${mode}";
      Nice = 19;
      # A monitor must never be the reason the box is unhealthy.
      TimeoutStartSec = "1min";
      # ping opens a raw ICMP socket, which is CAP_NET_RAW; nothing else here
      # needs a capability, hence the bounding set.
      CapabilityBoundingSet = [ "CAP_NET_RAW" ];
      PrivateTmp = true;
      ProtectHome = true;
      ProtectSystem = "strict";
      ProtectKernelModules = true;
      ProtectControlGroups = true;
      RestrictRealtime = true;
      RestrictSUIDSGID = true;
      MemoryDenyWriteExecute = true;
      SystemCallArchitectures = "native";
    }
    # A one-minute timer would otherwise write two "Started/Finished" journal
    # lines a minute onto root flash. The script's own stderr is still seen:
    # SyslogLevel lifts its output to warning, which LogLevelMax lets through —
    # the trap wireguard2mqtt documents (failures swallowed by LogLevelMax)
    # does not apply.
    // lib.optionalAttrs quiet {
      LogLevelMax = "warning";
      SyslogLevel = "warning";
    };
  };
in
{
  options.latency2mqtt = with lib; {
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
    user = mkOption { type = types.str; default = "latency2mqtt"; };
    password = mkOption {
      type = types.str;
      description = "Broker password; set from config.secrets.mqtt.users.";
    };

    count = mkOption {
      type = types.int;
      default = 5;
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
      description = "Loss in one run at or above which an alerting target is a problem. With 5 pings, 20% is one lost packet.";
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

  config = lib.mkIf cfg.enable {
    systemd.services.latency2mqtt = lib.recursiveUpdate
      (mkUnit {
        description = "latency2mqtt: ping probe to MQTT";
        mode = "probe";
        quiet = true;
      })
      {
        after = [ "network-online.target" "mosquitto.service" ];
      };

    systemd.timers.latency2mqtt = {
      description = "latency2mqtt: ping probe timer";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "2min";
        OnUnitActiveSec = cfg.interval;
        AccuracySec = "10s";
        Persistent = false;
      };
    };

    systemd.services.latency2mqtt-discovery = lib.recursiveUpdate
      (mkUnit {
        description = "latency2mqtt: publish Home Assistant MQTT discovery";
        mode = "discovery";
      })
      {
        wantedBy = [ "multi-user.target" ];
        after = [ "network-online.target" "mosquitto.service" ];
        wants = [ "network-online.target" ];
        serviceConfig = {
          Restart = "on-failure";
          RestartSec = "30s";
        };
      };

    # Manual, never timed. Needed after renaming a target or changing a key,
    # and after removing a target whose retained config would otherwise keep
    # its entities alive forever.
    systemd.services.latency2mqtt-purge = mkUnit {
      description = "latency2mqtt: purge Home Assistant MQTT discovery";
      mode = "purge";
    };
  };
}
