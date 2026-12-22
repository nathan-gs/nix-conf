# Daily incremental InsightFace tagger for PhotoPrism.
#
# Reads PhotoPrism's cached _720x720_fit.jpg thumbnails, matches faces against
# the reference bank in /var/lib/face-tagger/refs.npz, and writes native
# PhotoPrism labels (`person-<slug>` and `has-face`) via the local REST API.
# Unmatched high-quality face embeddings are stored in state.db for clustering.
{ config, lib, pkgs, ... }:
let
  pythonEnv = pkgs.python3.withPackages (ps: [
    ps.onnxruntime
    ps.pillow
    ps.numpy
  ]);

  workDir = "/var/lib/face-tagger";
  scriptDir = ../../ext/face-tagger;
  dbPass = config.secrets.mariadb.photoprism;

  coreFamily = [
    "person-femke"
    "person-nathan"
    "person-nikolai"
    "person-morgane"
  ];
  extendedFamily = [
    "person-annita"
    "person-wim"
    "person-fernanda"
    "person-amelie"
    "person-arne"
    "person-florian"
    "person-juliaan"
    "person-jo"
    "person-katrien"
    "person-kate"
    "person-anja"
    "person-syrah"
    "person-viola"
  ];

  sqlIn = names: lib.concatMapStringsSep ", " (n: "'${n}'") names;

  prioritySql = ''
    UPDATE labels SET label_priority = 10  WHERE label_slug LIKE 'person-%';
    UPDATE labels SET label_priority = 5   WHERE label_slug = 'has-face';
    UPDATE labels SET label_priority = 2   WHERE label_slug LIKE 'unknown-%';
    UPDATE labels SET label_priority = 50  WHERE label_slug IN (${sqlIn extendedFamily});
    UPDATE labels SET label_priority = 100 WHERE label_slug IN (${sqlIn coreFamily});
  '';

  clusterCmd = pkgs.writeShellScriptBin "photoprism-face-cluster" ''
    set -euo pipefail
    export FT_WORK_DIR="${workDir}"
    "${pythonEnv}/bin/python3" "${scriptDir}/manage_unknowns.py" cluster
    export MYSQL_PWD=${lib.escapeShellArg dbPass}
    "${pkgs.mariadb}/bin/mariadb" -u photoprism --socket=/run/mysqld/mysqld.sock photoprism -e "
      ${prioritySql}
    "
  '';

  renameCmd = pkgs.writeShellScriptBin "photoprism-face-rename" ''
    set -euo pipefail
    export FT_WORK_DIR="${workDir}"
    "${pythonEnv}/bin/python3" "${scriptDir}/manage_unknowns.py" rename "$@"
    export MYSQL_PWD=${lib.escapeShellArg dbPass}
    "${pkgs.mariadb}/bin/mariadb" -u photoprism --socket=/run/mysqld/mysqld.sock photoprism -e "
      ${prioritySql}
    "
  '';

  runScript = pkgs.writeShellScript "face-tagger-run" ''
    set -euo pipefail
    export MYSQL_PWD=${lib.escapeShellArg dbPass}
    mariadb_bin="${pkgs.mariadb}/bin/mariadb"
    mysql_args=(-u photoprism --socket=/run/mysqld/mysqld.sock photoprism)

    # Export active PhotoPrism images (newest first)
    "$mariadb_bin" "''${mysql_args[@]}" -B -N -e "
      SELECT p.photo_uid, f.file_hash, p.photo_year
      FROM photos p
      JOIN files f ON f.photo_id = p.id AND f.file_primary = 1 AND f.deleted_at IS NULL AND f.file_missing = 0
      WHERE p.deleted_at IS NULL AND p.photo_type = 'image'
      ORDER BY p.photo_year DESC, p.taken_at DESC;
    " > "${workDir}/all_photos.tsv"

    export FT_WORK_DIR="${workDir}"
    export FT_PHOTOS_TSV="${workDir}/all_photos.tsv"
    "${pythonEnv}/bin/python3" "${scriptDir}/tag_photos.py"
    "${pythonEnv}/bin/python3" "${scriptDir}/manage_unknowns.py" cluster

    # Keep tiered label priorities in sync so newly created Person-* and
    # Unknown-* labels appear in Library -> Labels in the right order.
    "$mariadb_bin" "''${mysql_args[@]}" -e "
      ${prioritySql}
    "
  '';
in
{
  environment.systemPackages = [
    clusterCmd
    renameCmd
  ];

  systemd.tmpfiles.rules = [
    "d ${workDir} 0750 nathan media -"
    "d ${workDir}/models 0750 nathan media -"
  ];

  systemd.services.face-tagger = {
    description = "Incremental InsightFace photo tagger for PhotoPrism";
    after = [ "photoprism.service" "mysql.service" ];
    wants = [ "photoprism.service" "mysql.service" ];
    serviceConfig = {
      Type = "oneshot";
      User = "nathan";
      Group = "media";
      Nice = 15;
      IOSchedulingClass = "idle";
      ExecStart = "${runScript}";
    };
  };

  systemd.timers.face-tagger = {
    description = "Daily incremental InsightFace photo tagging";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*-*-* 06:00:00";
      Persistent = true;
      RandomizedDelaySec = "15m";
    };
  };
}
