# Daily incremental InsightFace tagger for PhotoPrism.
#
# Reads PhotoPrism's cached _1280x1024_fit.jpg thumbnails (falling back to
# _720x720_fit.jpg), matches faces against
# the reference bank in /var/lib/face-tagger/refs.npz, and writes native
# PhotoPrism labels (`person-<slug>`, `has-face`, `unknown-XX`) via the local
# REST API. Unmatched high-quality face embeddings are stored in state.db for
# clustering. Uses only PhotoPrism's HTTP API — no database credentials are
# needed or embedded in the Nix store.
{ lib, pkgs, ... }:
let
  pythonEnv = pkgs.python3.withPackages (ps: [
    ps.onnxruntime
    ps.pillow
    ps.numpy
  ]);

  workDir = "/var/lib/face-tagger";
  backupDir = "/media/documents/nathan/onedrive_nathan_personal/backup/face-tagger";

  # Pinned InsightFace ONNX models (immutable, stored in /nix/store).
  detModel = pkgs.fetchurl {
    name = "det_10g.onnx";
    url = "https://huggingface.co/public-data/insightface/resolve/main/models/buffalo_l/det_10g.onnx";
    hash = "sha256-WDj3/gU2dbHHoItjPfSeevVJXO4Ek8fc9mlyALhbW5E=";
  };

  recModel = pkgs.fetchurl {
    name = "glintr100.onnx";
    url = "https://huggingface.co/MonsterMMORPG/tools/resolve/main/glintr100.onnx";
    hash = "sha256-SrHWQ11jliim8+UAjdT5Ke30xBJLGnFp4QSPn+9TTN8=";
  };

  modelDir = pkgs.linkFarm "face-tagger-models" [
    { name = "det_10g.onnx"; path = detModel; }
    { name = "glintr100.onnx"; path = recModel; }
  ];

  # Include only the Python source files (avoids pulling __pycache__ etc. into the store).
  scriptDir = lib.fileset.toSource {
    root = ../../ext/face-tagger;
    fileset = lib.fileset.unions [
      ../../ext/face-tagger/face_engine.py
      ../../ext/face-tagger/tag_photos.py
      ../../ext/face-tagger/manage_unknowns.py
      ../../ext/face-tagger/review_unknowns.py
    ];
  };

  clusterCmd = pkgs.writeShellScriptBin "photoprism-face-cluster" ''
    set -euo pipefail
    export FT_WORK_DIR="${workDir}"
    "${pythonEnv}/bin/python3" "${scriptDir}/manage_unknowns.py" cluster
    "${pythonEnv}/bin/python3" "${scriptDir}/manage_unknowns.py" sync-priorities
  '';

  renameCmd = pkgs.writeShellScriptBin "photoprism-face-rename" ''
    set -euo pipefail
    export FT_WORK_DIR="${workDir}"
    "${pythonEnv}/bin/python3" "${scriptDir}/manage_unknowns.py" rename "$@"
    "${pythonEnv}/bin/python3" "${scriptDir}/manage_unknowns.py" sync-priorities
  '';

  ignoreCmd = pkgs.writeShellScriptBin "photoprism-face-ignore" ''
    set -euo pipefail
    export FT_WORK_DIR="${workDir}"
    "${pythonEnv}/bin/python3" "${scriptDir}/manage_unknowns.py" ignore "$@"
  '';

  reviewCmd = pkgs.writeShellScriptBin "photoprism-face-review" ''
    set -euo pipefail
    export FT_WORK_DIR="${workDir}"
    export FT_MODEL_DIR="${modelDir}"
    "${pythonEnv}/bin/python3" "${scriptDir}/review_unknowns.py" "$@"
  '';

  runScript = pkgs.writeShellScript "photoprism-face-tagger-run" ''
    set -euo pipefail
    export FT_WORK_DIR="${workDir}"
    export FT_MODEL_DIR="${modelDir}"
    export FT_PHOTOS_TSV=""
    export FT_LIMIT="''${FT_LIMIT:-1000}"
    "${pythonEnv}/bin/python3" "${scriptDir}/tag_photos.py"
    "${pythonEnv}/bin/python3" "${scriptDir}/manage_unknowns.py" cluster
    "${pythonEnv}/bin/python3" "${scriptDir}/manage_unknowns.py" sync-priorities

    # Safe online backup of refs.npz + refs_r100.npz + manual_refs.npz + state.db (WAL-safe) to OneDrive backup folder.
    mkdir -pm 0770 "${backupDir}"
    for f in refs.npz refs_r100.npz manual_refs.npz ignored.npz people.json; do
      if [ -f "${workDir}/$f" ]; then
        install -m 0644 "${workDir}/$f" "${backupDir}/$f.tmp"
        mv -f "${backupDir}/$f.tmp" "${backupDir}/$f"
      fi
    done
    if [ -f "${workDir}/state.db" ]; then
      "${pythonEnv}/bin/python3" -c '
import os, sqlite3
src = sqlite3.connect("${workDir}/state.db")
dst = sqlite3.connect("${backupDir}/state.db.tmp")
src.backup(dst)
dst.close()
src.close()
os.replace("${backupDir}/state.db.tmp", "${backupDir}/state.db")
'
    fi
  '';
in
{
  environment.systemPackages = [
    clusterCmd
    renameCmd
    ignoreCmd
    reviewCmd
  ];

  systemd.tmpfiles.rules = [
    "d ${workDir} 0750 nathan media -"
    "d ${workDir}/models 0750 nathan media -"
  ];

  systemd.services.photoprism-face-tagger = {
    description = "Incremental InsightFace photo tagger for PhotoPrism";
    after = [ "photoprism.service" "media-documents.mount" ];
    wants = [ "photoprism.service" "media-documents.mount" ];
    unitConfig.RequiresMountsFor = "/media/documents";
    serviceConfig = {
      Type = "oneshot";
      User = "nathan";
      Group = "media";
      Nice = 15;
      IOSchedulingClass = "idle";
      ExecStart = "${runScript}";

      # Hardening
      NoNewPrivileges = true;
      PrivateTmp = true;
      PrivateDevices = true;
      ProtectSystem = "strict";
      ProtectHome = true;
      ProtectKernelTunables = true;
      ProtectControlGroups = true;
      ReadWritePaths = [ workDir "/media/documents/nathan/onedrive_nathan_personal/backup" ];
      ReadOnlyPaths = [ "/var/lib/photoprism/cache/thumbnails" ];
    };
  };

  # Timer disabled while reviewing in manual 1,000-photo batches.
  # Re-enable after the backfill completes.
  # systemd.timers.photoprism-face-tagger = {
  #   description = "Daily incremental InsightFace photo tagging";
  #   wantedBy = [ "timers.target" ];
  #   timerConfig = {
  #     OnCalendar = "*-*-* 06:00:00";
  #     Persistent = true;
  #     RandomizedDelaySec = "15m";
  #   };
  # };
}
