# Shared helpers for Home Assistant MQTT-discovery publishers
# (services/monitoring/server-health2mqtt.nix, wireguard2mqtt.nix,
# network2mqtt.nix, and services/network/blocky.nix).
{ lib, pkgs }:

rec {
  genId = id:
    lib.toLower (builtins.replaceStrings [ "/" "." " " "-" ] [ "_" "_" "_" "_" ] id);

  # Build a single { topic, payload } entry for Home Assistant MQTT discovery.
  #
  # Either pass `path` (full topic-shaped identity, e.g. "${prefix}.cpu_temperature")
  # or `key` (appended as "${topic}.${key}"). `field` defaults to `key`.
  # `nullable = true` attaches an availability_template so missing/null fields
  # render as unavailable instead of logging garbage states.
  mkEntity =
    { component ? "sensor"
    , topic
    , device
    , label
    , path ? null
    , key ? null
    , field ? key
    , valueTemplate ? null
    , nullable ? false
    , expireAfter ? null
    , extra ? { }
    }:
    let
      effectivePath =
        if path != null then path
        else if key != null then "${topic}.${key}"
        else throw "mqtt-discovery.mkEntity: pass either `path` or `key`";
      id = genId effectivePath;
    in
    {
      topic = "homeassistant/${component}/${id}/config";
      payload = {
        inherit device;
        name = label;
        unique_id = id;
        default_entity_id = "${component}.${id}";
        state_topic = topic;
        value_template =
          if valueTemplate != null then valueTemplate
          else "{{ value_json.${field} }}";
      }
      // lib.optionalAttrs (expireAfter != null) {
        expire_after = expireAfter;
      }
      // lib.optionalAttrs nullable {
        availability_topic = topic;
        availability_template =
          "{{ 'online' if value_json.${field} is defined and value_json.${field} is not none else 'offline' }}";
      }
      // extra;
    };

  mkSensor = args: mkEntity (args // { component = "sensor"; });

  # Standard binary_sensor (device_class: problem) backed by `problem_count`
  # with the whole JSON record attached as attributes.
  mkProblem =
    { topic
    , device
    , path ? null
    , key ? "problem"
    , label ? "Problem"
    , expireAfter ? null
    , extra ? { }
    }:
    mkEntity {
      component = "binary_sensor";
      inherit topic device path key label expireAfter;
      valueTemplate = "{{ 'ON' if value_json.problem_count | int(0) > 0 else 'OFF' }}";
      extra = {
        device_class = "problem";
        payload_on = "ON";
        payload_off = "OFF";
        json_attributes_topic = topic;
      } // extra;
    };

  # Base hardened oneshot systemd service for an ext/*2mqtt.sh publisher.
  mkUnit =
    { description
    , script
    , mode
    , path
    , environment
    , timeoutStartSec ? "2min"
    , quiet ? false
    , extraServiceConfig ? { }
    }:
    {
      inherit description path environment;
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${pkgs.bash}/bin/bash ${script} ${mode}";
        Nice = 19;
        TimeoutStartSec = timeoutStartSec;
        PrivateTmp = true;
        ProtectHome = true;
        RestrictRealtime = true;
        RestrictSUIDSGID = true;
        SystemCallArchitectures = "native";
      }
      // lib.optionalAttrs quiet {
        LogLevelMax = "warning";
        SyslogLevel = "warning";
      }
      // extraServiceConfig;
    };

  # Retained discovery unit: runs at boot/switch and retries until the broker
  # (and WireGuard tunnel, on remote hosts) is accepting connections.
  mkDiscoveryService = { mkUnit, name }:
    lib.recursiveUpdate
      (mkUnit {
        description = "${name}: publish Home Assistant MQTT discovery";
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

  # Manual (never timed) purge unit: clears retained discovery configs.
  mkPurgeService = { mkUnit, name }:
    mkUnit {
      description = "${name}: purge Home Assistant MQTT discovery";
      mode = "purge";
    };
}
