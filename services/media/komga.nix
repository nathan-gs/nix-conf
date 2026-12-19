{ config, pkgs, lib, ... }:

{

  services.komga = {
    enable = true;
    user = "nathan";
    settings.server.port = 32142;
    openFirewall = false;
  };

  systemd.services.komga.environment.LD_LIBRARY_PATH = lib.mkAfter (lib.makeLibraryPath [
    pkgs.libarchive
    pkgs.libjxl
    pkgs.libheif
  ]);

  # Internal-only (LAN/WireGuard) using the shared wildcard cert (services/network/nginx.nix).
  services.nginx.internalProxies.read = {
    port = 32142;
    websockets = true;
    basicAuth = config.secrets.nginx.basicAuth;
    extraConfig = "proxy_buffering off;";
    locationExtraConfig = "proxy_pass_header Authorization;";
  };

}
