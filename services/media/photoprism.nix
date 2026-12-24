{ config, pkgs, lib, ... }:

{

  users.groups.media.members = [ "photoprism" ];
  users.groups.users.members = ["photoprism" ];

  services.photoprism = {
    enable = true;
    storagePath = "/var/lib/photoprism";
    originalsPath = "/media/documents/nathan/onedrive_nathan_personal/fn-fotos";
    importPath = "${config.services.photoprism.storagePath}/import";
    settings = {
      PHOTOPRISM_FACE_SCORE = "5";
      PHOTOPRISM_AUTH_MODE = "public";
      PHOTOPRISM_ORIGINALS_LIMIT = "-1";
      PHOTOPRISM_DETECT_NSFW = "false";
      PHOTOPRISM_SITE_URL = "https://photoprism.nathan.gs/";
      PHOTOPRISM_LOG_LEVEL = "info";
      PHOTOPRISM_DATABASE_DRIVER = "mysql";
      PHOTOPRISM_DATABASE_NAME = "photoprism";
      PHOTOPRISM_DATABASE_USER = "photoprism";
      PHOTOPRISM_DATABASE_PASSWORD = config.secrets.mariadb.photoprism;
      PHOTOPRISM_DATABASE_SERVER = "/run/mysqld/mysqld.sock";
      PHOTOPRISM_SIDECAR_YAML = "false";
      PHOTOPRISM_WORKERS = "2";
      PHOTOPRISM_DISABLE_BACKUPS = "true";
      PHOTOPRISM_DISABLE_RESTART = "true";
      PHOTOPRISM_DISABLE_WEBDAV = "true";
      PHOTOPRISM_DEBUG = "false";
      PHOTOPRISM_DISABLE_TLS = "true";
      PHOTOPRISM_DISABLE_VIPS = "true";
      PHOTOPRISM_DISABLE_FACES = "true";
      PHOTOPRISM_DISABLE_CLASSIFICATION = "true";
      PHOTOPRISM_THUMB_SIZE = "1280";
    };
    package = pkgs.photoprism;
  };

  # Public cert covers only photoprism.nathan.gs; internal .l/.wg names use
  # the shared wildcard cert (services/network/nginx.nix).
  services.nginx.cloudflareAcmeDomains = [ "photoprism.nathan.gs" ];

  services.photoprism-ha-auth.enable = true;

  # Public vhost (needed for corporate-VPN laptops that cannot reach LAN/WG).
  # Gated by Cloudflare-only origin check + HTTP Basic Auth + HA push 2FA.
  services.nginx.virtualHosts."photoprism.nathan.gs" = let
    authPort = config.services.photoprism-ha-auth.port;
  in {
    forceSSL = true;
    useACMEHost = "photoprism.nathan.gs";
    basicAuth = config.secrets.nginx.basicAuth;
    extraConfig = ''
      if ($cf_or_trusted = 0) { return 444; }
    '';
    locations."/" = {
      proxyPass = "http://127.0.0.1:2342";
      proxyWebsockets = true;
      extraConfig = ''
        auth_request /_pp_auth/check;
        error_page 403 = @pp_auth_login;
      '';
    };
    locations."= /_pp_auth/check" = {
      extraConfig = ''
        internal;
        proxy_pass http://127.0.0.1:${toString authPort}/check;
        proxy_pass_request_body off;
        proxy_set_header Content-Length "";
        proxy_set_header X-Original-URI $request_uri;
        proxy_set_header X-Auth-User $remote_user;
        proxy_set_header Cookie $http_cookie;
        proxy_set_header X-Real-IP $remote_addr;
      '';
    };
    locations."@pp_auth_login" = {
      extraConfig = ''
        rewrite ^ /redirect break;
        proxy_pass http://127.0.0.1:${toString authPort};
        proxy_method GET;
        proxy_pass_request_body off;
        proxy_set_header Content-Length "";
        proxy_set_header X-Original-URI $request_uri;
        proxy_set_header Accept $http_accept;
      '';
    };
    locations."= /_pp_auth/login" = {
      proxyPass = "http://127.0.0.1:${toString authPort}/login";
      extraConfig = ''
        proxy_cookie_path off;
        proxy_set_header X-Auth-User $remote_user;
      '';
    };
    locations."= /_pp_auth/start" = {
      proxyPass = "http://127.0.0.1:${toString authPort}/start";
      extraConfig = ''
        proxy_cookie_path off;
        proxy_set_header X-Auth-User $remote_user;
      '';
    };
    locations."= /_pp_auth/status" = {
      proxyPass = "http://127.0.0.1:${toString authPort}/status";
      extraConfig = ''
        proxy_cookie_path off;
        proxy_set_header X-Auth-User $remote_user;
      '';
    };
    locations."/slideshow" = {
      extraConfig = "deny all;";
    };
  };

  # LAN/WireGuard only: no basic auth, reachable over both http and https
  # (forceSSL = false -> addSSL). Uses the shared internal wildcard cert.
  services.nginx.internalProxies.photoprism = {
    port = 2342;
    websockets = true;
    forceSSL = false;
    extraLocations."/slideshow" = {
      proxyPass = "http://127.0.0.1:${toString config.services.photoprism-slideshow.port}";
    };
  };

  services.photoprism-slideshow = {
    enable = true;
    dsn = "jdbc:mysql://photoprism:${config.secrets.mariadb.photoprism}@localhost/photoprism?unix_socket=/run/mysqld/mysqld.sock&charset=utf8mb4";
    interval = 60;
  };

  # JVM exits with 143 (128+SIGTERM) on normal shutdown; treat as success
  systemd.services.photoprism-slideshow.serviceConfig.SuccessExitStatus = "143";

  systemd.services.photoprism = {
    unitConfig.RequiresMountsFor = "/media/documents";
    after = [ "media-documents.mount" ];
    wants = [ "media-documents.mount" ];
    serviceConfig = {
      DynamicUser = lib.mkOverride 0 false;
      User = lib.mkOverride 0 "nathan";
      Group = lib.mkOverride 0 "media";
    };
  };



  systemd.services.photoprism-prioritize = {
    description = "Dynamically adjust PhotoPrism CPUQuota based on recent activity";
    wantedBy = [ "multi-user.target" ];
    path = [ pkgs.gawk pkgs.busybox ];
    script = ''source ${../../ext/photoprism-prioritize.sh}'';
  };

  services.mysql = {
    ensureDatabases = [ "photoprism" ];
    ensureUsers = [
      {
        name = "photoprism";
        ensurePermissions = {
          "photoprism.*" = "ALL PRIVILEGES";
        };
      }
    ];
  };


}
