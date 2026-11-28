{ config, pkgs, lib, ... }:

{

  nixpkgs.config.allowUnfree = true;

  services.jellyfin = {
    enable = true;
    openFirewall = true;
    group = "media";

    # VAAPI, not QSV: nhtpc's i3-8100 is Coffee Lake (Gen9). The only QSV
    # runtime in nixpkgs that still covers Gen9 is intel-media-sdk, which is
    # EOL and marked insecure; vpl-gpu-rt is Gen12+ only, so QSV failed with
    # "Error creating a MFX session: -9" and every transcode (incl. subtitle
    # burn-in) died with ffmpeg exit 171. VAAPI drives the same iHD engines.
    hardwareAcceleration = {
      enable = true;
      type = "vaapi";
      device = "/dev/dri/renderD128";
    };
    # Make the settings below authoritative: encoding.xml is rewritten on every
    # start (old copy kept as encoding.xml.backup-*), so the Transcoding page in
    # the dashboard is effectively read-only. Change them here instead.
    forceEncodingConfig = true;
    transcoding = {
      enableHardwareEncoding = true;
      enableToneMapping = false; # no HDR sources; VAAPI tonemap needs OpenCL
      # UHD 630 decode support; no AV1 on Gen9.
      hardwareDecodingCodecs = {
        h264 = true;
        hevc = true;
        hevc10bit = true;
        mpeg2 = true;
        vc1 = true;
        vp8 = true;
        vp9 = true;
      };
    };
  };

  # Upstream runs jellyfin with UMask 0077, so subtitles/NFOs/images it saves
  # next to the media come out 0600 and are unreadable for the rest of the
  # media group. Its own state dirs are 0700 via tmpfiles, so this only
  # loosens what it writes under /media.
  systemd.services.jellyfin.serviceConfig.UMask = lib.mkForce "0002";

  users.groups.media.members = [ "jellyfin" ];


  # DNS-01 so the cert also covers m.l.nathan.gs / m.wg.nathan.gs, which only
  # resolve on the LAN/WireGuard and can't satisfy an HTTP-01 challenge.
  security.acme.certs."m.nathan.gs" = {
    group = "nginx";
    dnsProvider = "cloudflare";
    environmentFile = pkgs.writeText "acme-m-cloudflare-env" ''
      CLOUDFLARE_EMAIL=${config.secrets.cloudflare.authEmail}
      CLOUDFLARE_API_KEY=${config.secrets.cloudflare.authKey}
    '';
    extraDomainNames = [ "m.l.nathan.gs" "m.wg.nathan.gs" ];
  };

  services.nginx.virtualHosts."m.nathan.gs" = {
    forceSSL = true;
    useACMEHost = "m.nathan.gs";
    serverAliases = [ "m.l.nathan.gs" "m.wg.nathan.gs" ];
    # m.nathan.gs stays public; the .l/.wg aliases are internal-only.
    extraConfig = ''
      if ($homenet_reject) { return 403; }
    '';
    locations."/" = {
      proxyPass = "http://127.0.0.1:8096";
      proxyWebsockets = true; # needed if you need to use WebSocket
      extraConfig =
        ''
          # required when the target is also TLS server with multiple hosts
          proxy_ssl_server_name on;
          # required when the server wants to use HTTP Authentication
          proxy_pass_header Authorization;

          client_max_body_size 0;
          proxy_redirect off;
          proxy_buffering off;
        '';
    };
  };

  hardware.graphics = {
    enable = true;
    extraPackages = with pkgs; [
      intel-media-driver
      intel-vaapi-driver
      intel-compute-runtime
    ];
  };

}
