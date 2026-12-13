{ config, lib, pkgs, ... }:
let
  onedriveCommon = import ./onedrive-common.nix { inherit pkgs lib; };
  # WebSocket push notifications are enabled by default in onedrive 2.5
  # (disable_websocket_support = false) when webhooks are not configured, so no
  # public nginx vhost or ACME cert is needed for instant remote sync.
  startScript = onedriveCommon.mkStartScript {
    name = "onedrive-nhtpc";
    mode = "--monitor";
  };
in
{
  # Continuous monitor (interactive / primary sync host).
  # nnas uses services/onedrive-schedule.nix instead.
  systemd.services.onedrive_nathan_personal = {
    description = "Onedrive Nathan";
    after = [ "network-online.target" "media-documents.mount" ];
    wants = [ "network-online.target" "media-documents.mount" ];
    unitConfig = {
      RequiresMountsFor = "/media/documents";
    };
    path = [ pkgs.openssl ];
    serviceConfig = {
      ExecStart = "${startScript}";
      User = "nathan";
      Restart = "on-failure";
      RestartSec = "60s";
      Nice = 10;
      IOSchedulingClass = "best-effort";
      IOSchedulingPriority = 6;
    };
    environment.SSL_CERT_FILE = "/etc/ssl/certs/ca-bundle.crt";
    wantedBy = [ "multi-user.target" ];
  };
}
