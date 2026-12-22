# Daily incremental InsightFace tagger for PhotoPrism.
#
# Reads PhotoPrism's cached _720x720_fit.jpg thumbnails, matches faces against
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

  # Include only the Python source files (avoids pulling __pycache__ etc. into the store).
  scriptDir = lib.fileset.toSource {
    root = ../../ext/face-tagger;
    fileset = lib.fileset.unions [
      ../../ext/face-tagger/face_engine.py
      ../../ext/face-tagger/tag_photos.py
      ../../ext/face-tagger/manage_unknowns.py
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

  runScript = pkgs.writeShellScript "photoprism-face-tagger-run" ''
    set -euo pipefail
    export FT_WORK_DIR="${workDir}"
    export FT_PHOTOS_TSV=""
    "${pythonEnv}/bin/python3" "${scriptDir}/tag_photos.py"
    "${pythonEnv}/bin/python3" "${scriptDir}/manage_unknowns.py" cluster
    "${pythonEnv}/bin/python3" "${scriptDir}/manage_unknowns.py" sync-priorities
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

  systemd.services.photoprism-face-tagger = {
    description = "Incremental InsightFace photo tagger for PhotoPrism";
    after = [ "photoprism.service" ];
    wants = [ "photoprism.service" ];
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
      ReadWritePaths = [ workDir ];
      ReadOnlyPaths = [ "/var/lib/photoprism/cache/thumbnails" ];
    };
  };

  systemd.timers.photoprism-face-tagger = {
    description = "Daily incremental InsightFace photo tagging";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*-*-* 06:00:00";
      Persistent = true;
      RandomizedDelaySec = "15m";
    };
  };
}
