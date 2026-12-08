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
  cloudflareRanges = import ../data/cloudflare-ips.nix;
in
{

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
      ${lib.concatMapStringsSep "\n      " (r: "set_real_ip_from ${r};") cloudflareRanges}
      real_ip_header CF-Connecting-IP;
    '';

    # Explicit catch-all default server so unknown/bare-IP requests never fall
    # into whichever real vhost sorts first alphabetically.
    # - Port 443: rejectSSL emits `ssl_reject_handshake on;`, dropping unknown
    #   or missing SNI handshakes without presenting any certificate.
    # - Port 80: `deny all;` returns 403 and logs `access forbidden by rule`,
    #   which still feeds the nginx-forbidden-custom fail2ban jail.
    virtualHosts."_" = {
      default = true;
      rejectSSL = true;
      extraConfig = "deny all;";
    };
  };

  security.acme = {
    acceptTerms = true;
    defaults.email = config.secrets.email;

    # Single wildcard cert for all internal-only *.l.nathan.gs and *.wg.nathan.gs
    # vhosts. Using wildcards keeps internal service names (z2m, dns, ha, ...)
    # out of public Certificate Transparency logs and avoids issuing a separate
    # DNS-01 cert per internal service.
    certs."internal-wildcard" = {
      domain = "*.l.nathan.gs";
      extraDomainNames = [ "*.wg.nathan.gs" ];
      group = "nginx";
      dnsProvider = "cloudflare";
      environmentFile = pkgs.writeText "acme-internal-wildcard-cloudflare-env" ''
        CLOUDFLARE_EMAIL=${config.secrets.cloudflare.authEmail}
        CLOUDFLARE_API_KEY=${config.secrets.cloudflare.authKey}
      '';
    };
  };

  environment.etc."fail2ban/filter.d/nginx-http-auth-custom.conf".source = ./fail2ban/nginx-http-auth-custom.conf;
  environment.etc."fail2ban/filter.d/nginx-forbidden-custom.conf".source = ./fail2ban/nginx-forbidden-custom.conf;

  services.fail2ban.jails = {
    nginx-http-auth-custom = {
      filter = "nginx-http-auth-custom";
      enabled = true;
    };

    # Scanners denied by an access rule (see the filter for why that is only
    # ever a scanner). A handful of hosts are the overwhelming majority of the
    # traffic -- one of them managed 2999 requests in 60 seconds -- so the
    # point of this jail is to cut a burst off after the first second rather
    # than to catch the long tail of one-shot drive-by probes, which no
    # maxretry can ever see. bantime-increment is on globally
    # (services/fail2ban.nix), so a host that comes back escalates from the
    # hour below.
    nginx-forbidden-custom = {
      settings = {
        enabled = true;
        filter = "nginx-forbidden-custom";
        maxretry = 5;
        findtime = 600;
        bantime = 3600;
      };
    };
  };

}
