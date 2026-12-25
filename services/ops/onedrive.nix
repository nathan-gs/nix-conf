# Declarative OneDrive sync for both nhtpc (mode = "monitor", continuous
# WebSocket-backed --monitor) and nnas (mode = "scheduled", daily oneshot
# --sync with download_only and cgroup memory/CPU limits).
#
# Stateful files (refresh_token, items.sqlite3, .config.hash, .config.backup)
# remain in /var/lib/onedrive/onedrive_nathan_personal/; only `config` is
# managed by Nix.
{ config, lib, pkgs, ... }:
let
  cfg = config.services.onedriveNathan;
  isScheduled = cfg.mode == "scheduled";

  confDir = "/var/lib/onedrive/onedrive_nathan_personal";

  skipFiles = [
    "/Documents/Big Data*"
    "/Documents/DataSets*"
    "/Documents/FN*"
    "/Documents/MS*"
    "/Documents/Spark-aaS*"
    "/Documents/NixCloud*"
    "/Documents/Nathan's Notebook*"
    "/Documents/Virdata*"
    "~*"
    ".~*"
    "*.tmp"
    "*.swp"
    "*.partial"
    "*.one"
    "*.onetoc2"
  ];

  skipDirs = [
    "Family Room"
    "/Documents/OneNote Notebooks/*"
  ];

  baseConfig = ''
    sync_dir = "/media/documents/nathan/onedrive_nathan_personal"
    skip_file = "${lib.concatStringsSep "|" skipFiles}"
    skip_dir = "${lib.concatStringsSep "|" skipDirs}"
    threads = "2"
  '';

  extraConfig =
    if isScheduled then ''
      download_only = "true"
      force_session_upload = "false"
    '' else ''
      # Default is 12 cycles (12 * 300s = 60m), which re-scans all ~125k items
      # every ~75 minutes (~11 min wall time, ~5% avg CPU). 288 = once per day.
      monitor_fullscan_frequency = "288"
    '';

  modeFlag = if isScheduled then "--sync" else "--monitor";
  scriptName = if isScheduled then "onedrive-nnas" else "onedrive-nhtpc";

  # Installs the Nix-generated config into confDir and runs
  # `--resync --resync-auth` ONLY when the config differs from either `config`
  # or onedrive's own `.config.backup` (which onedrive updates once a resync
  # is accepted). In monitor mode the resync runs as a separate one-shot
  # `--sync` before `exec onedrive --monitor` so `--resync` does not remain in
  # the long-running daemon's argv.
  configFile = pkgs.writeText "${scriptName}-config" (baseConfig + extraConfig);

  startScript = pkgs.writeShellScript "${scriptName}-start" ''
    set -euo pipefail
    confdir="${confDir}"
    src="${configFile}"

    if ! ${pkgs.diffutils}/bin/cmp -s "$src" "$confdir/config" \
       || ! ${pkgs.diffutils}/bin/cmp -s "$src" "$confdir/.config.backup"; then
      echo "onedrive: config changed, installing new config and running --resync"
      ${pkgs.coreutils}/bin/install -m 0644 "$src" "$confdir/config"
      ${if isScheduled then ''
        exec ${pkgs.onedrive}/bin/onedrive --sync --confdir="$confdir" --resync --resync-auth
      '' else ''
        ${pkgs.onedrive}/bin/onedrive --sync --confdir="$confdir" --resync --resync-auth
      ''}
    fi

    exec ${pkgs.onedrive}/bin/onedrive ${modeFlag} --confdir="$confdir"
  '';
in
{
  options.services.onedriveNathan.mode = lib.mkOption {
    type = lib.types.enum [ "monitor" "scheduled" ];
    default = "monitor";
    description = ''
      "monitor": continuous --monitor daemon (primary host, nhtpc).
      "scheduled": daily oneshot download-only --sync with cgroup caps (nnas).
    '';
  };

  config = {
    systemd.services.onedrive_nathan_personal = {
      description =
        if isScheduled then "Onedrive Nathan (scheduled sync)"
        else "Onedrive Nathan";
      after = [ "network-online.target" "media-documents.mount" ];
      wants = [ "network-online.target" "media-documents.mount" ];
      unitConfig = {
        RequiresMountsFor = "/media/documents";
      };
      path = [ pkgs.openssl ];
      environment.SSL_CERT_FILE = "/etc/ssl/certs/ca-bundle.crt";
      wantedBy = lib.optionals (!isScheduled) [ "multi-user.target" ];

      serviceConfig =
        {
          ExecStart = "${startScript}";
          User = "nathan";
        }
        // (
          if !isScheduled then {
            Restart = "on-failure";
            RestartSec = "60s";
            Nice = 10;
            IOSchedulingClass = "best-effort";
            IOSchedulingPriority = 6;
          } else {
            Type = "oneshot";
            Nice = 15;
            IOSchedulingClass = "idle";
            IOSchedulingPriority = 7;
            # Large tree walk on slow disks can take a while (a full DB consistency
            # check + sync exceeded 6h on 2026-12-06).
            TimeoutStartSec = "10h";

            # Bound page-cache churn inside this cgroup so hashing ~40 GB on a
            # 3.8 GiB Atom does not drive global reclaim / compaction stalls.
            MemoryAccounting = true;
            MemoryHigh = "800M";
            MemoryMax = "1500M";
            CPUWeight = 20;
            CPUQuota = "75%";
          }
        );
    };

    systemd.timers.onedrive_nathan_personal = lib.mkIf isScheduled {
      description = "Scheduled Onedrive sync";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = "*-*-* 09:00:00";
        Persistent = true;
        RandomizedDelaySec = "15m";
      };
    };
  };
}
