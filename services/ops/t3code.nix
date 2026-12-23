{ config, pkgs, lib, ... }:
let
  port = 3773;
  nathanUid = config.users.users.nathan.uid;
  userManagerUnit = "user@${toString nathanUid}.service";

  ndeskIp =
    (lib.findFirst (d: d.name == "ndesk")
      (throw "services/ops/t3code.nix: 'ndesk' missing from homeNetwork.devices")
      config.homeNetwork.devices
    ).ip;

  # Pull from nixpkgs-unstable so the wrapped claude-code and codex match
  # profiles/dev-packages.nix (and pick up enableTelemetry = false by default).
  t3codePkg = pkgs.nixpkgs-unstable.t3code.override {
    enableClaude = true;
    enableCodex = true;
  };

  # Override global nginx defaults (services/network/nginx.nix) that clash with
  # T3 Code: 10m body cap vs 50 MiB file / 80 MiB image / 18 MiB voice uploads,
  # 60s proxy timeout vs idle /ws connections, and proxy_cookie_path injecting
  # duplicate HttpOnly + SameSite=strict over T3 Code's own SameSite=Lax cookie.
  proxyLocationExtraConfig = ''
    client_max_body_size 100m;
    proxy_read_timeout 3600s;
    proxy_send_timeout 3600s;
    proxy_buffering off;
    proxy_cookie_path / "/; Secure";
  '';
in
{
  # Expose the wrapped `t3` CLI (e.g. `t3 pair`) to the user shell.
  environment.systemPackages = [ t3codePkg ];

  # Keep nathan's systemd user manager running across reboots without an active
  # login so T3 Code's agentScope can isolate each agent in its own transient
  # user scope under app-t3code-agents.slice.
  users.users.nathan.linger = true;

  systemd.services.t3code = {
    description = "T3 Code headless server";
    wantedBy = [ "multi-user.target" ];
    after = [ "network.target" userManagerUnit ];
    wants = [ userManagerUnit ];

    unitConfig = {
      StartLimitIntervalSec = 300;
      StartLimitBurst = 5;
    };

    environment = {
      HOME = "/home/nathan";
      XDG_RUNTIME_DIR = "/run/user/${toString nathanUid}";
      # Include system tools (nix, git, jq, ...) and user-local CLIs
      # (e.g. ACP/registry agents installed by T3 Code); the t3 wrapper
      # itself prepends claude, codex, gh, and git.
      PATH = lib.mkForce "/home/nathan/.local/bin:/run/wrappers/bin:/run/current-system/sw/bin";
    };

    serviceConfig = {
      Type = "simple";
      User = "nathan";
      Group = "users";
      WorkingDirectory = "/home/nathan";
      ExecStart = "${t3codePkg}/bin/t3 serve --host 127.0.0.1 --port ${toString port}";
      # Match upstream boot-service resilience: keep the server alive if a
      # child tool OOMs, and SIGTERM the main process first so SQLite WAL
      # checkpoints cleanly before any stragglers are killed.
      KillMode = "mixed";
      OOMPolicy = "continue";
      ManagedOOMPreference = "avoid";
      MemoryLow = "1536M";
      CPUWeight = 1000;
      IOWeight = 1000;
      Restart = "always";
      RestartSec = 5;
    };
  };

  # Nightly WAL-safe backup of T3 Code threads, settings, themes, and
  # attachments to the btrfs-snapshotted OneDrive backup folder. Scheduled
  # right after home-assistant-backup (03:42) so it reuses the same disk wake
  # window and completes before OneDrive syncs (09:00). Secrets/auth tokens are
  # omitted on purpose; clients can re-pair on restore.
  systemd.services.t3code-backup = {
    description = "T3 Code userdata backup";
    path = [ pkgs.coreutils pkgs.gnutar pkgs.gzip pkgs.sqlite ];
    unitConfig.RequiresMountsFor = "/media/documents";
    serviceConfig = {
      Type = "oneshot";
      User = "nathan";
      Group = "users";
    };
    script = ''
      set -euo pipefail
      userdata="/home/nathan/.t3/userdata"
      target="/media/documents/nathan/onedrive_nathan_personal/backup"

      if [ ! -d "$userdata" ]; then
        exit 0
      fi

      mkdir -pm 0775 "$target"
      stage="$(mktemp -d)"
      trap 'rm -rf "$stage"' EXIT

      if [ -f "$userdata/statev2.sqlite" ]; then
        sqlite3 "$userdata/statev2.sqlite" ".backup '$stage/statev2.sqlite'"
      fi

      for item in settings.json keybindings.json environment-id themes attachments; do
        if [ -e "$userdata/$item" ]; then
          cp -a "$userdata/$item" "$stage/"
        fi
      done

      tmp_archive="$target/.t3code.tar.gz.tmp"
      tar -czf "$tmp_archive" -C "$stage" .
      mv -f "$tmp_archive" "$target/t3code.tar.gz"
    '';
    startAt = "*-*-* 03:45:00";
  };

  # Single-label *.l.nathan.gs and *.wg.nathan.gs names match the
  # internal-wildcard ACME cert. The .wg names resolve via blocky's
  # wg.nathan.gs wildcard record; the .l names are explicit aliases on
  # nhtpc in modules/home-network.nix.
  services.nginx.internalProxies."t3-nhtpc" = {
    inherit port;
    websockets = true;
    locationExtraConfig = proxyLocationExtraConfig;
  };

  services.nginx.virtualHosts."t3-ndesk.l.nathan.gs" = {
    serverAliases = [ "t3-ndesk.wg.nathan.gs" ];
    forceSSL = true;
    useACMEHost = "internal-wildcard";
    extraConfig = config.homeNetwork.nginxLanOnly;
    locations."/" = {
      proxyPass = "http://${ndeskIp}:${toString port}";
      proxyWebsockets = true;
      extraConfig = proxyLocationExtraConfig;
    };
  };
}
