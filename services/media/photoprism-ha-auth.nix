{ config, pkgs, lib, ... }:
let
  cfg = config.services.photoprism-ha-auth;
in
{
  options.services.photoprism-ha-auth = with lib; {
    enable = mkEnableOption "Home Assistant push-approval 2FA daemon for PhotoPrism";

    port = mkOption {
      type = types.port;
      default = 2349;
      description = "Loopback port listened on by photoprism-ha-auth.";
    };

    haUrl = mkOption {
      type = types.str;
      default = "http://127.0.0.1:8123";
      description = "Local Home Assistant base URL.";
    };

    haNotifyService = mkOption {
      type = types.str;
      default = "mobile_app_fphone";
      description = "Home Assistant notify.* target service name (without the 'notify.' prefix).";
    };

    haTokenFile = mkOption {
      type = types.str;
      default = "/var/lib/photoprism-ha-auth/ha-token";
      description = ''
        Path to a file containing a Home Assistant long-lived access token.
        Read on each approval push so creating or rotating the token does not
        require restarting the service or storing it in the Nix store.
      '';
    };

    sessionTtlSeconds = mkOption {
      type = types.int;
      default = 86400;
      description = "Lifetime of the signed approval session cookie in seconds.";
    };

    challengeTtlSeconds = mkOption {
      type = types.int;
      default = 120;
      description = "How long a pending push-approval challenge stays valid in seconds.";
    };
  };

  config = lib.mkIf cfg.enable {
    users.users.photoprism-ha-auth = {
      isSystemUser = true;
      group = "photoprism-ha-auth";
    };
    users.groups.photoprism-ha-auth = { };

    systemd.services.photoprism-ha-auth = {
      description = "Home Assistant push-approval 2FA daemon for PhotoPrism";
      after = [ "network.target" "home-assistant.service" ];
      wants = [ "home-assistant.service" ];
      wantedBy = [ "multi-user.target" ];

      serviceConfig = {
        User = "photoprism-ha-auth";
        Group = "photoprism-ha-auth";
        StateDirectory = "photoprism-ha-auth";
        StateDirectoryMode = "0700";

        ExecStart = lib.concatStringsSep " " [
          "${pkgs.python3}/bin/python3"
          "${../../ext/photoprism-ha-auth.py}"
          "--host 127.0.0.1"
          "--port ${toString cfg.port}"
          "--ha-url ${lib.escapeShellArg cfg.haUrl}"
          "--ha-notify-service ${lib.escapeShellArg cfg.haNotifyService}"
          "--ha-token-file ${lib.escapeShellArg cfg.haTokenFile}"
          "--session-key-file /var/lib/photoprism-ha-auth/session.key"
          "--session-ttl ${toString cfg.sessionTtlSeconds}"
          "--challenge-ttl ${toString cfg.challengeTtlSeconds}"
        ];

        Restart = "on-failure";
        RestartSec = "5s";

        # Hardening
        NoNewPrivileges = true;
        PrivateTmp = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        LockPersonality = true;
        MemoryDenyWriteExecute = true;
        CapabilityBoundingSet = "";
        RestrictAddressFamilies = [ "AF_INET" "AF_INET6" "AF_UNIX" ];
      };
    };
  };
}
