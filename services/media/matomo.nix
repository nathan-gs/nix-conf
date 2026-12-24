{ config, pkgs, lib, ... }:

let
  matomoDomain = "t.nathan.gs";

  # Marketplace installs write into the Matomo tree; that is immutable in
  # the Nix store. Bake plugins into the package instead.
  mcpServer = pkgs.callPackage ../../pkgs/matomo-plugin-mcp-server.nix { };
  provider = pkgs.callPackage ../../pkgs/matomo-plugin-provider.nix { };
  matomoWithPlugins = pkgs.nixpkgs-unstable.matomo.overrideAttrs (old: {
    postInstall = (old.postInstall or "") + ''
      cp -a ${mcpServer}/share/plugins/McpServer $out/share/plugins/McpServer
      cp -a ${provider}/share/plugins/Provider $out/share/plugins/Provider
    '';
  });

  authLog = "/var/log/nginx/matomo-auth.log";

  # Exit 0 (= never ban) for our own WAN address, as last seen by
  # cloudflare-dyndns. See the matomo-auth-custom jail below.
  isOwnWanIp = pkgs.writeShellScript "fail2ban-is-own-wan-ip" ''
    exec ${pkgs.gnugrep}/bin/grep -qxF -- "$1" /var/lib/cloudflare-dyndns/last-ip
  '';
in
{
  # The login form and the API/MCP endpoint are reachable from the internet, so
  # rejected credentials are logged separately and banned on the second one.
  # Matomo answers 401 to a bad API token and 403 to a failed login POST;
  # merely opening the login page is neither. The shared access.log cannot be
  # used for this: it does not say which vhost a request was for.
  services.nginx.commonHttpConfig = ''
    # A 401 is an attempt unless it carries a session cookie and no credential:
    # that is a dashboard tab whose session expired, still polling its widgets.
    map "$http_authorization$arg_token_auth:$cookie_MATOMO_SESSID" $matomo_401_is_attempt {
      default 1;
      "~^:." 0;
    }
    map "$status:$request_method" $matomo_auth_failed {
      default 0;
      "~^401:" $matomo_401_is_attempt;
      "403:POST" 1;
    }
    # No client-supplied text: nothing to confuse fail2ban, no tokens on disk.
    log_format matomo_auth '$remote_addr [$time_local] $status';
  '';

  # fail2ban refuses to start when a jail's log file is missing.
  systemd.tmpfiles.rules = [ "f ${authLog} 0640 nginx nginx -" ];

  environment.etc."fail2ban/filter.d/matomo-auth-custom.conf".source =
    ../network/fail2ban/matomo-auth-custom.conf;

  # Two rejected credentials within a day bans the client for a day, on every
  # vhost (nginx-deny), doubling for repeat offenders (bantime-increment).
  #
  # Our own WAN address is exempt, like the LAN and WireGuard already are:
  # t.nathan.gs resolves to Cloudflare at home too, so the whole house arrives
  # from that one address. Claude Code alone sends 401s in pairs when its token
  # is missing or stale, which is an instant ban for everyone.
  services.fail2ban.jails.matomo-auth-custom.settings = {
    enabled = true;
    filter = "matomo-auth-custom";
    backend = "auto";
    logpath = authLog;
    maxretry = 2;
    findtime = 86400;
    bantime = 86400;
    ignorecommand = "${isOwnWanIp} <ip>";
    action = "%(action_)s\n         nginx-deny[name=%(__name__)s]";
  };

  # Reach our own Matomo directly instead of through Cloudflare. Matomo refuses
  # every API call from an IP over its failed-login limit (set below), valid
  # tokens included, so the archiver must not share the house's WAN address
  # with whichever client holds a stale token.
  networking.hosts."127.0.0.1" = [ matomoDomain ];

  services.matomo = {
    enable = true;

    hostname = matomoDomain;

    package = matomoWithPlugins;

    nginx = {
      serverName = matomoDomain;
      serverAliases = [ "t.scrydon.com" ];

      enableACME = true;
      forceSSL    = true;
      # Only accept traffic arriving via Cloudflare (or LAN/WireGuard) so
      # scanners hitting the WAN IP directly cannot bypass Cloudflare WAF.
      extraConfig = ''
        if ($cf_or_trusted = 0) { return 444; }
      '';

      locations = {
        # Everything but the tracker goes through index.php, so visitors'
        # /mt and /matomo.php hits can never count as login attempts. An
        # access_log here replaces the default one, hence both.
        "= /index.php".extraConfig = ''
          access_log /var/log/nginx/access.log;
          access_log ${authLog} matomo_auth if=$matomo_auth_failed;
        '';

        # Only this one location: /mt → /matomo.php (exact match, GET/POST allowed)
        "= /mt" = {
          priority = 100;  # higher than most defaults to catch it early
          extraConfig = ''
            # Rewrite the request URI so Matomo sees it as /matomo.php
            rewrite ^/mt$ /matomo.php last;

            # Important: tell Matomo the original requested path (helps with some internal logic)
            # (optional but recommended when rewriting the tracker endpoint)
            proxy_set_header X-Original-URI $request_uri;

            # Let it fall through to the existing PHP handler for /matomo.php
          '';
        };

        # Optional but useful: also support /mt? with query string (most tracking requests have ?idsite=...&...)
        "~ ^/mt(\\?.*)?$" = {
          priority = 100;
          extraConfig = ''
            rewrite ^/mt(.*)$ /matomo.php$1 last;
            proxy_set_header X-Original-URI $request_uri;
          '';
        };
      };
  
    };
  };

  services.mysql = {
    ensureDatabases = [ "matomo" ];
    ensureUsers = [
      {
        name = "matomo";
        ensurePermissions = {
          "matomo.*" = "ALL PRIVILEGES";
        };
      }
    ];
  };

  services.matomo.periodicArchiveProcessing = true;

  # Archive every 5 minutes instead of the module's hourly default. A run on
  # nhtpc costs ~0.5s CPU for the four sites, and past days are archived once
  # and never again, so the cadence only changes how stale *today* is.
  # Matomo skips re-archiving today while the existing archive is younger
  # than time_before_today_archive_considered_outdated (default 900s), so
  # that is lowered to match below — otherwise 2 of every 3 runs are no-ops.
  systemd.timers.matomo-archive-processing.timerConfig.OnCalendar =
    lib.mkForce "*:0/5";

  # Silence routine INFO lines (~45 lines every 5 min) and systemd lifecycle
  # chatter, while keeping WARNING/ERROR/PHP output and non-zero exit codes.
  systemd.services.matomo-archive-processing = {
    # Matomo's CliMulti\Process::awkExistsAndRunsCorrectly() unconditionally
    # shells out to `echo "..." | awk ... 2>/dev/null` even when `ps` is absent.
    # Without awk in PATH, the right side exits 127 and occasionally closes the
    # pipe before echo writes, logging "sh: line 1: echo: write error: Broken pipe".
    # Only gawk is added here (not procps) to keep archiving on its existing path.
    path = [ pkgs.gawk ];
    serviceConfig = {
      ExecStart = lib.mkForce [
        ""
        "${pkgs.writeShellScript "matomo-archive-quiet" ''
          set -euo pipefail
          ${config.services.matomo.package}/bin/matomo-console core:archive \
            --url=https://${matomoDomain} \
            | ${pkgs.gawk}/bin/awk '!/^INFO[[:space:]]+\[/' >&2
        ''}"
      ];
      LogLevelMax = "warning";
      SyslogLevel = "warning";
    };
  };

  # Increase PHP memory limit for Matomo archive processing
  # Default 128M causes empty responses on week/month/year report archiving
  services.phpfpm.pools.matomo.phpOptions.memory_limit = "512M";

  # The setup script only runs when phpfpm starts, and the module restarts that
  # on package changes alone, so a changed setting would otherwise sit unapplied
  # until the next Matomo update.
  systemd.services.phpfpm-matomo.restartTriggers = [
    (builtins.hashString "sha256" config.systemd.services.matomo-setup-update.script)
  ];

  # Files are in the package; activation writes Plugins[] into config.ini.php.
  systemd.services.matomo-setup-update.script = lib.mkAfter ''
    if test -f /var/lib/matomo/config/config.ini.php &&
       grep -q -F "[database]" /var/lib/matomo/config/config.ini.php; then
      matomo-console plugin:activate McpServer
      matomo-console plugin:activate Provider
      # Keep in step with the archive timer above.
      matomo-console config:set --section=General \
        --key=time_before_today_archive_considered_outdated --value=300
      # Matomo's own per-IP limiter: 3 failed logins an hour (2 retries; it
      # blocks above this number) instead of 21. It also sees wrong 2FA codes,
      # which are a plain 200 and so invisible to the fail2ban jail.
      matomo-console config:set --section=Login --key=maxAllowedRetries --value=2
      matomo-console config:set --section=Login --key=allowedRetriesTimeRange --value=60
      matomo-console config:set ${lib.escapeShellArg
        "Login.whitelisteBruteForceIps=${builtins.toJSON config.homeNetwork.trustedSources}"}
      # Use SMTP directly: /etc/msmtprc is root-only (0600), so the matomo user
      # cannot use sendmail/msmtp for scheduled update notifications.
      matomo-console config:set --section=mail \
        --key=defaultHostnameIfEmpty --value="nathan.gs"
      matomo-console config:set --section=mail --key=transport --value="smtp"
      matomo-console config:set --section=mail \
        --key=host --value=${lib.escapeShellArg config.secrets.smtp.host}
      matomo-console config:set --section=mail \
        --key=port --value=${toString config.secrets.smtp.port}
      matomo-console config:set --section=mail --key=type --value="LOGIN"
      matomo-console config:set --section=mail \
        --key=username --value=${lib.escapeShellArg config.secrets.smtp.user}
      matomo-console config:set --section=mail \
        --key=password --value=${lib.escapeShellArg config.secrets.smtp.password} >/dev/null
      matomo-console config:set --section=mail --key=encryption --value="tls"
    fi
  '';
}