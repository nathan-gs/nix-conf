# Shared declarative OneDrive config + conditional-resync launcher for both
# nhtpc (continuous --monitor) and nnas (scheduled --sync).
#
# Stateful files (refresh_token, items.sqlite3, .config.hash, .config.backup)
# remain in /var/lib/onedrive/onedrive_nathan_personal/; only `config` is
# managed by Nix.
{ pkgs, lib }:
let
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
in
{
  inherit confDir;

  # Installs the Nix-generated config into confDir and passes
  # `--resync --resync-auth` ONLY when the config differs from either `config`
  # or onedrive's own `.config.backup` (which onedrive updates once a resync
  # is accepted). Normal restarts skip `--resync`, and an interrupted resync
  # retries cleanly on the next start.
  mkStartScript = { name, mode, extraConfig ? "" }:
    let
      configFile = pkgs.writeText "${name}-config" (baseConfig + extraConfig);
    in
    pkgs.writeShellScript "${name}-start" ''
      set -euo pipefail
      confdir="${confDir}"
      src="${configFile}"

      extra=()
      if ! ${pkgs.diffutils}/bin/cmp -s "$src" "$confdir/config" \
         || ! ${pkgs.diffutils}/bin/cmp -s "$src" "$confdir/.config.backup"; then
        echo "onedrive: config changed, installing new config and running --resync"
        ${pkgs.coreutils}/bin/install -m 0644 "$src" "$confdir/config"
        extra=(--resync --resync-auth)
      fi

      exec ${pkgs.onedrive}/bin/onedrive ${mode} --confdir="$confdir" "''${extra[@]}"
    '';
}
