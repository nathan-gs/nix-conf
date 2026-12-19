{ config, pkgs, lib, ... }:
let
  # Cloudflare's published edge ranges. The list is a GENERATED file, refreshed
  # nightly by auto-upgrade (see data/cloudflare-ips.nix for the mechanics)
  # so it cannot quietly rot: Cloudflare moves these rarely, but "rarely" is
  # exactly the cadence a hand-maintained list is worst at tracking.
  #
  # A stale list fails safe either way: a range Cloudflare has added but we do
  # not know about simply goes back to showing the edge address, and one they
  # have retired is at worst a range we no longer receive traffic from. It
  # never trusts something it shouldn't.
  cloudflareRanges = import ../../data/cloudflare-ips.nix;

  cloudflareAcmeEnvFile = pkgs.writeText "acme-cloudflare-env" ''
    CLOUDFLARE_EMAIL=${config.secrets.cloudflare.authEmail}
    CLOUDFLARE_API_KEY=${config.secrets.cloudflare.authKey}
  '';

  banDir = "/var/lib/nginx-fail2ban";

  # Managed by fail2ban's nginx-deny action: writes per-jail `deny <ip>;`
  # files included by nginx so misbehaving clients are blocked by their real
  # IP ($remote_addr from CF-Connecting-IP) even when proxied via Cloudflare.
  fail2banNginxDeny = pkgs.writeShellScript "fail2ban-nginx-deny" ''
    set -euo pipefail
    export PATH="${lib.makeBinPath [ pkgs.coreutils pkgs.gnugrep pkgs.systemd pkgs.util-linux ]}"

    op="$1"
    jail="$2"
    ip="''${3:-}"

    # Only accept safe jail names.
    [[ "$jail" =~ ^[a-zA-Z0-9_-]+$ ]] || exit 1

    mkdir -p "${banDir}"
    file="${banDir}/''${jail}.conf"

    reload_nginx() {
      if systemctl is-active --quiet nginx.service; then
        systemctl reload nginx.service
      fi
    }

    (
      flock -x 9
      case "$op" in
        start|stop)
          if [[ -e "$file" ]]; then
            rm -f "$file"
            reload_nginx
          fi
          ;;
        ban)
          [[ "$ip" =~ ^[0-9a-fA-F:.]+$ ]] || exit 1
          line="deny ''${ip};"
          touch "$file"
          chmod 0644 "$file"
          if ! grep -qxF "$line" "$file"; then
            printf '%s\n' "$line" >> "$file"
            reload_nginx
          fi
          ;;
        unban)
          [[ "$ip" =~ ^[0-9a-fA-F:.]+$ ]] || exit 1
          if [[ -f "$file" ]]; then
            tmp="$(mktemp "${banDir}/.''${jail}.XXXXXX")"
            grep -vxF "deny ''${ip};" "$file" > "$tmp" || true
            chmod 0644 "$tmp"
            mv "$tmp" "$file"
            reload_nginx
          fi
          ;;
        *)
          exit 1
          ;;
      esac
    ) 9>"${banDir}/.lock"
  '';

  mkInternalVhost = name: p:
    lib.nameValuePair "${name}.l.nathan.gs" (
      {
        useACMEHost = "internal-wildcard";
        serverAliases = [ "${name}.wg.nathan.gs" ];
        extraConfig =
          config.homeNetwork.nginxLanOnly
          + lib.optionalString (p.extraConfig != "") ("\n" + p.extraConfig);
        locations = {
          "${p.location}" = {
            proxyPass = "http://127.0.0.1:${toString p.port}${lib.optionalString (p.location != "/") p.location}";
            proxyWebsockets = p.websockets;
          } // lib.optionalAttrs (p.locationExtraConfig != "") {
            extraConfig = p.locationExtraConfig;
          };
        } // p.extraLocations;
      }
      // (if p.forceSSL then { forceSSL = true; } else { addSSL = true; })
      // lib.optionalAttrs (p.basicAuth != { }) { inherit (p) basicAuth; }
    );
in
{
  options.services.nginx = with lib; {
    # Shorthand for internal-only services served on <name>.l.nathan.gs and
    # <name>.wg.nathan.gs using the shared internal-wildcard ACME cert and
    # homeNetwork.nginxLanOnly source ACL.
    internalProxies = mkOption {
      type = types.attrsOf (types.submodule {
        options = {
          port = mkOption { type = types.port; };
          location = mkOption { type = types.str; default = "/"; };
          websockets = mkOption { type = types.bool; default = false; };
          forceSSL = mkOption {
            type = types.bool;
            default = true;
            description = "If false, uses addSSL so plain HTTP stays reachable too.";
          };
          basicAuth = mkOption { type = types.attrsOf types.str; default = { }; };
          extraConfig = mkOption { type = types.lines; default = ""; };
          locationExtraConfig = mkOption { type = types.lines; default = ""; };
          extraLocations = mkOption { type = types.attrsOf types.anything; default = { }; };
        };
      });
      default = { };
    };

    # Public domains needing a Cloudflare DNS-01 ACME cert owned by group nginx.
    cloudflareAcmeDomains = mkOption {
      type = types.listOf types.str;
      default = [ ];
    };
  };

  config = {
    networking.firewall.allowedTCPPorts = [ 80 443 ];
    services.nginx = {
      enable = true;

      # Use recommended settings
      recommendedGzipSettings = true;
      recommendedOptimisation = true;
      recommendedProxySettings = true;
      recommendedTlsSettings = true;

      commonHttpConfig = ''
        # Add HSTS header with preloading to HTTPS requests.
        # Adding this header to HTTP requests is discouraged
        map $scheme $hsts_header {
            https   "max-age=31536000; includeSubdomains; preload";
        }
        add_header Strict-Transport-Security $hsts_header always;

        # Enable CSP for your services.
        add_header Content-Security-Policy "object-src 'self'; base-uri 'self';" always;

        # Minimize information leaked to other domains
        add_header Referrer-Policy "origin-when-cross-origin" always;

        # Disable embedding as a frame
        add_header X-Frame-Options SAMEORIGIN always;

        # Prevent injection of code in other mime types (XSS Attacks)
        add_header X-Content-Type-Options nosniff always;

        # This might create errors
        proxy_cookie_path / "/; secure; HttpOnly; SameSite=strict";

        proxy_headers_hash_max_size 1024;
        proxy_headers_hash_bucket_size 128;

        # Restore the real client address behind Cloudflare.
        #
        # Cloudflare proxies the public names, so without this every request that
        # arrives through it has $remote_addr set to a Cloudflare edge. The access
        # log, the geo block below and every fail2ban jail then see the edge and
        # never the client -- which is not merely blind but actively harmful: the
        # home-assistant jail has already banned 172.71.232.40, 141.101.96.3 and
        # 141.101.68.126, all Cloudflare edges. The first of those is the edge
        # that carries the Android companion app's webhooks, so that ban blocked
        # our own traffic while leaving the actual scanner untouched.
        #
        # Trusting CF-Connecting-IP from Cloudflare's ranges rewrites $remote_addr
        # in the post-read phase, before logging, geo/map and deny run, so:
        #   - the access log records the client instead of the edge;
        #   - fail2ban's nginx jails ban the client;
        #   - the X-Forwarded-For that recommendedProxySettings appends is
        #     $proxy_add_x_forwarded_for, whose last hop is $remote_addr, so it
        #     now ends with the client. Home Assistant trusts 127.0.0.1 and walks
        #     the chain from the right, so it lands on the client too rather than
        #     stopping at the edge (its own http settings live in HA's .storage,
        #     set through the UI, not here).
        #
        # Only Cloudflare's ranges are trusted, so a client hitting the public IP
        # directly cannot forge this: it is not in the list, so its
        # CF-Connecting-IP header is ignored entirely.
        #
        # This leaves the geo guard below intact. It reads $remote_addr and so
        # sees the rewritten value, but Cloudflare only ever forwards traffic
        # that reached it from the internet, so a rewritten address is always
        # public and can never match the LAN or WireGuard ranges.
        #
        # Note it does nothing for hairpinned LAN traffic: a browser on the LAN
        # resolving a public name exits to the router and comes back from our own
        # WAN address, direct rather than via Cloudflare. That address stays
        # untrusted here and is not in trustedSources, so a jail can still ban it
        # and lock the whole house out of the public names at once. Split-horizon
        # DNS for the public names is the fix for that, not real_ip.
        ${lib.concatMapStringsSep "\n        " (r: "set_real_ip_from ${r};") cloudflareRanges}
        real_ip_header CF-Connecting-IP;

        # Block direct-to-WAN-IP origin bypass on Cloudflare-proxied vhosts.
        # Checks $realip_remote_addr (the TCP peer IP *before* CF-Connecting-IP
        # rewriting) against Cloudflare's edge ranges plus local LAN/WireGuard.
        # Public vhosts opt in with `if ($cf_or_trusted = 0) { return 444; }`.
        geo $realip_remote_addr $cf_or_trusted {
          default 0;
          ::1 1;
          ${lib.concatMapStringsSep "\n          " (r: "${r} 1;") (cloudflareRanges ++ config.homeNetwork.trustedSources)}
        }

        # Real-IP bans maintained by fail2ban's nginx-deny action (blocks
        # misbehaving clients even when traffic arrives through Cloudflare).
        # Glob include succeeds cleanly when empty (incl. build-time nginx -t).
        include ${banDir}/*.conf;
      '';

      # Explicit catch-all default server so unknown/bare-IP requests never fall
      # into whichever real vhost sorts first alphabetically.
      # - Port 443: rejectSSL emits `ssl_reject_handshake on;`, dropping unknown
      #   or missing SNI handshakes without presenting any certificate.
      # - Port 80: `deny all;` returns 403 and logs `access forbidden by rule`,
      #   which still feeds the nginx-forbidden-custom fail2ban jail.
      virtualHosts =
        {
          "_" = {
            default = true;
            rejectSSL = true;
            extraConfig = "deny all;";
          };
        }
        // lib.mapAttrs' mkInternalVhost config.services.nginx.internalProxies;
    };

    security.acme = {
      acceptTerms = true;
      defaults.email = config.secrets.email;

      # Single wildcard cert for all internal-only *.l.nathan.gs and *.wg.nathan.gs
      # vhosts. Using wildcards keeps internal service names (z2m, dns, ha, ...)
      # out of public Certificate Transparency logs and avoids issuing a separate
      # DNS-01 cert per internal service.
      certs =
        {
          "internal-wildcard" = {
            domain = "*.l.nathan.gs";
            extraDomainNames = [ "*.wg.nathan.gs" ];
            group = "nginx";
            dnsProvider = "cloudflare";
            environmentFile = cloudflareAcmeEnvFile;
          };
        }
        // lib.listToAttrs (map (domain: lib.nameValuePair domain {
          group = "nginx";
          dnsProvider = "cloudflare";
          environmentFile = cloudflareAcmeEnvFile;
        }) config.services.nginx.cloudflareAcmeDomains);
    };

    systemd.tmpfiles.rules = [
      "d ${banDir} 0755 root root -"
    ];

    # Upstream fail2ban.service runs with ProtectSystem=strict, so grant write
    # access to the nginx-deny ban directory, and restart fail2ban whenever the
    # action script changes (edits to action.d alone don't touch jail.local).
    systemd.services.fail2ban = {
      restartTriggers = [ fail2banNginxDeny ];
      serviceConfig.ReadWritePaths = [ banDir ];
    };

    environment.etc."fail2ban/action.d/nginx-deny.conf".text = ''
      [Definition]
      actionstart = ${fail2banNginxDeny} start <name>
      actionstop = ${fail2banNginxDeny} stop <name>
      actioncheck =
      actionban = ${fail2banNginxDeny} ban <name> <ip>
      actionunban = ${fail2banNginxDeny} unban <name> <ip>
    '';

    environment.etc."fail2ban/filter.d/nginx-http-auth-custom.conf".source = ./fail2ban/nginx-http-auth-custom.conf;
    environment.etc."fail2ban/filter.d/nginx-forbidden-custom.conf".source = ./fail2ban/nginx-forbidden-custom.conf;
    environment.etc."fail2ban/filter.d/nginx-404-custom.conf".source = ./fail2ban/nginx-404-custom.conf;

    services.fail2ban.jails = {
      nginx-http-auth-custom = {
        settings = {
          enabled = true;
          filter = "nginx-http-auth-custom";
          action = "%(action_)s\n         nginx-deny[name=%(__name__)s]";
        };
      };

      # Scanners denied by an access rule (see the filter for why that is only
      # ever a scanner). A handful of hosts are the overwhelming majority of the
      # traffic -- one of them managed 2999 requests in 60 seconds -- so the
      # point of this jail is to cut a burst off after the first second rather
      # than to catch the long tail of one-shot drive-by probes, which no
      # maxretry can ever see. bantime-increment is on globally
      # (services/network/fail2ban.nix), so a host that comes back escalates
      # from the hour below.
      nginx-forbidden-custom = {
        settings = {
          enabled = true;
          filter = "nginx-forbidden-custom";
          maxretry = 3;
          findtime = 3600;
          bantime = 3600;
          action = "%(action_)s\n         nginx-deny[name=%(__name__)s]";
        };
      };

      # Wordlist/path scanners generating repeated 404s on public vhosts (e.g.
      # t.nathan.gs). Ignores routine browser auto-requests (favicon, robots,
      # apple-touch-icon, manifests, .well-known). Uses file backend since nginx
      # writes access logs to /var/log/nginx/access.log rather than journald.
      nginx-404-custom = {
        settings = {
          enabled = true;
          filter = "nginx-404-custom";
          backend = "auto";
          logpath = "/var/log/nginx/access.log";
          maxretry = 5;
          findtime = 180;
          bantime = 3600;
          action = "%(action_)s\n         nginx-deny[name=%(__name__)s]";
        };
      };
    };
  };
}
