# Allow nhtpc media-rsync (services/ops/media-rsync.nix) and auto-upgrade repo
# push (services/ops/auto-upgrade.nix) to connect as nathan, restricted via
# forced command so a compromised nhtpc cannot get a shell on nnas.
{ config, pkgs, ... }:
let
  nhtpcBackupCommand = pkgs.writeShellScript "nhtpc-backup-ssh-cmd" ''
    set -euo pipefail
    set -f # disable pathname expansion

    cmd="''${SSH_ORIGINAL_COMMAND:-}"

    case "$cmd" in
      "git-receive-pack '/etc/nixos/secrets'"|"git-receive-pack /etc/nixos/secrets")
        exec ${pkgs.gitMinimal}/bin/git-receive-pack /etc/nixos/secrets
        ;;
      "git-receive-pack '/etc/nixos/nix-conf'"|"git-receive-pack /etc/nixos/nix-conf")
        exec ${pkgs.gitMinimal}/bin/git-receive-pack /etc/nixos/nix-conf
        ;;
      "git -C /etc/nixos/secrets config receive.denyCurrentBranch updateInstead &&"*"git -C /etc/nixos/nix-conf config receive.denyCurrentBranch updateInstead")
        ${pkgs.gitMinimal}/bin/git -C /etc/nixos/secrets config receive.denyCurrentBranch updateInstead
        exec ${pkgs.gitMinimal}/bin/git -C /etc/nixos/nix-conf config receive.denyCurrentBranch updateInstead
        ;;
      "rsync --server "*)
        if [[ "$cmd" == *[";&|\`\$<>()'\""]* || "$cmd" == *".."* ]]; then
          echo "nhtpc-backup: rejected unsafe rsync command" >&2
          exit 1
        fi
        read -r -a args <<< "$cmd"
        for arg in "''${args[@]}"; do
          case "$arg" in
            --files-from*|--exclude-from*|--include-from*|--log-file*|--temp-dir*|--backup-dir*|--config*)
              echo "nhtpc-backup: rejected rsync option $arg" >&2
              exit 1
              ;;
          esac
        done
        n=''${#args[@]}
        if (( n < 4 )) || [[ "''${args[$((n - 2))]}" != "." ]] || [[ "''${args[$((n - 1))]}" != "/media/media" && "''${args[$((n - 1))]}" != "/media/media/" ]]; then
          echo "nhtpc-backup: rsync target must be /media/media/" >&2
          exit 1
        fi
        exec ${pkgs.rsync}/bin/rsync "''${args[@]:1}"
        ;;
      *)
        echo "nhtpc-backup: command not allowed" >&2
        exit 1
        ;;
    esac
  '';
in
{
  users.users.nathan.openssh.authorizedKeys.keys = [
    "restrict,command=\"${nhtpcBackupCommand}\" ${config.secrets.ssh.nhtpc-backup.pub}"
  ];
}
