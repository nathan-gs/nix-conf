{ config, pkgs, lib, ... }:

let
  remoteHost = "nnas.wg";
  remoteUser = "nathan";
  source = "/media/media/";
  dest = "${remoteUser}@${remoteHost}:/media/media/";

  sshOpts = lib.concatStringsSep " " (
    config.nhtpcBackupSsh.sshOpts ++ [
      "-o ServerAliveInterval=60"
      "-o ServerAliveCountMax=5"
    ]
  );

  rsyncScript = pkgs.writeShellScript "media-rsync" ''
    set -euo pipefail

    echo "=== media-rsync $(date -Is) ==="
    echo "Source: ${source}"
    echo "Dest:   ${dest}"

    # Mirror /media/media → nnas. Videos are already compressed; skip -z.
    # --partial/--partial-dir: resume multi-day first sync over a slow link.
    # --delete-after: only remove dest files after the transfer succeeds.
    # --bwlimit intentionally below the ~22 Mbit WG path (~12 Mbit) so
    # this backup cannot saturate the inter-site link.
    ${pkgs.rsync}/bin/rsync \
      --archive \
      --human-readable \
      --info=stats2 \
      --partial \
      --partial-dir=.rsync-partial \
      --delete-after \
      --timeout=600 \
      --bwlimit=1500 \
      --exclude='.rsync-partial/' \
      --exclude='lost+found/' \
      --exclude='tmp/' \
      -e "${pkgs.openssh}/bin/ssh ${sshOpts}" \
      ${source} \
      ${dest}

    echo "=== media-rsync finished $(date -Is) ==="
  '';
in
{
  imports = [ ../../modules/nhtpc-backup-ssh.nix ];

  nhtpcBackupSsh.enable = true;

  systemd.services.media-rsync = {
    description = "rsync /media/media from nhtpc to nnas (backup)";
    after = [ "network-online.target" "media-media.mount" ];
    wants = [ "network-online.target" ];
    unitConfig = {
      RequiresMountsFor = "/media/media";
    };
    path = [ pkgs.rsync pkgs.openssh pkgs.util-linux pkgs.coreutils ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${rsyncScript}";
      # First catch-up over ~22 Mbit/s can run for many days
      TimeoutStartSec = "0";
      Nice = 10;
      IOSchedulingClass = "best-effort";
      IOSchedulingPriority = 6;
    };
  };

  systemd.timers.media-rsync = {
    description = "Daily media rsync to nnas";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      # After local btrfs snapshots (03:00) and auto-upgrade (04:00/05:00)
      OnCalendar = "*-*-* 06:00:00";
      Persistent = true;
      RandomizedDelaySec = "10m";
    };
  };
}
