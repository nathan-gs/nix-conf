# Shared nhtpc -> nnas SSH key and pinned nnas host key for unattended jobs
# (services/ops/auto-upgrade.nix repo push and services/ops/media-rsync.nix).
{ config, pkgs, lib, ... }:
let
  cfg = config.nhtpcBackupSsh;
  stateDir = "/var/lib/nhtpc-backup-ssh";
  identityFile = "${stateDir}/id_ed25519";
  knownHostsFile = "${stateDir}/known_hosts";

  identitySource = pkgs.writeText "nhtpc-backup-id_ed25519" config.secrets.ssh.nhtpc-backup.private;

  # nnas host key (ed25519) — pinned for non-interactive StrictHostKeyChecking.
  nnasHostKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAINuzacgoV7F8Ep4qwnovJZIDOoSea2mrghb7E2LNWFJz";
  knownHostsSource = pkgs.writeText "nhtpc-backup-known_hosts" ''
    nnas.wg ${nnasHostKey}
    ${config.homeNetwork.wgHosts.nnas} ${nnasHostKey}
  '';
in
{
  options.nhtpcBackupSsh = with lib; {
    enable = mkEnableOption "shared nhtpc-backup SSH key and nnas known_hosts";

    stateDir = mkOption {
      type = types.str;
      readOnly = true;
      default = stateDir;
    };

    identityFile = mkOption {
      type = types.str;
      readOnly = true;
      default = identityFile;
    };

    knownHostsFile = mkOption {
      type = types.str;
      readOnly = true;
      default = knownHostsFile;
    };

    sshOpts = mkOption {
      type = types.listOf types.str;
      readOnly = true;
      default = [
        "-i ${identityFile}"
        "-o IdentitiesOnly=yes"
        "-o UserKnownHostsFile=${knownHostsFile}"
        "-o StrictHostKeyChecking=yes"
        "-o BatchMode=yes"
        "-o ConnectTimeout=30"
      ];
      description = "Base SSH options for unattended connections using the nhtpc-backup key.";
    };
  };

  config = lib.mkIf cfg.enable {
    system.activationScripts.nhtpc-backup-ssh-credentials = lib.stringAfter [ "users" ] ''
      mkdir -p ${stateDir}
      chmod 700 ${stateDir}
      ${pkgs.coreutils}/bin/install -m 0600 ${identitySource} ${identityFile}
      ${pkgs.coreutils}/bin/install -m 0644 ${knownHostsSource} ${knownHostsFile}
    '';
  };
}
