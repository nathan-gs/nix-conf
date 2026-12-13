{ config, lib, pkgs, ... }:
let
  onedriveCommon = import ./onedrive-common.nix { inherit pkgs lib; };
  startScript = onedriveCommon.mkStartScript {
    name = "onedrive-nhtpc";
    mode = "--monitor";
    extraConfig = ''
      webhook_enabled = "true"
      webhook_public_url = "https://onedrive.nathan.gs/webhooks/onedrive"
    '';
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

  # DNS-01 ACME so renewals stay reliable behind Cloudflare's orange-cloud proxy.
  security.acme.certs."onedrive.nathan.gs" = {
    group = "nginx";
    dnsProvider = "cloudflare";
    environmentFile = pkgs.writeText "acme-onedrive-cloudflare-env" ''
      CLOUDFLARE_EMAIL=${config.secrets.cloudflare.authEmail}
      CLOUDFLARE_API_KEY=${config.secrets.cloudflare.authKey}
    '';
  };

  # Webhook for live sync — only imported on nhtpc (not nnas).
  services.nginx.virtualHosts."onedrive.nathan.gs" = {
    forceSSL = true;
    useACMEHost = "onedrive.nathan.gs";
    # Only accept traffic arriving via Cloudflare (or LAN/WireGuard) so
    # direct WAN-IP hits cannot bypass Cloudflare WAF.
    extraConfig = ''
      if ($cf_or_trusted = 0) { return 444; }
    '';
    locations."/webhooks/onedrive" = {
      proxyPass = "http://127.0.0.1:8888";
      proxyWebsockets = true;
      extraConfig = ''
        proxy_ssl_server_name on;
      '';
    };
    locations."/" = {
      extraConfig = "deny all;";
    };
  };
}
