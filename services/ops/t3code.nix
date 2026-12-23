{ config, pkgs, lib, ... }:
let
  port = 3773;
  ndeskIp =
    (lib.findFirst (d: d.name == "ndesk")
      (throw "services/ops/t3code.nix: 'ndesk' missing from homeNetwork.devices")
      config.homeNetwork.devices
    ).ip;

  t3codePkg = pkgs.t3code.override {
    enableClaude = true;
    enableCodex = true;
  };
in
{
  # Expose the wrapped `t3` CLI (e.g. `t3 pair`) to the user shell.
  environment.systemPackages = [ t3codePkg ];

  systemd.services.t3code = {
    description = "T3 Code headless server";
    wantedBy = [ "multi-user.target" ];
    after = [ "network.target" ];

    environment = {
      HOME = "/home/nathan";
      T3CODE_HOST = "127.0.0.1";
      T3CODE_PORT = toString port;
      # Include system tools (nix, git, jq, rg, ...) and user-local CLIs
      # (e.g. ACP/registry agents installed by T3 Code); the t3 wrapper
      # itself prepends claude, codex, gh, and git.
      PATH = lib.mkForce "/home/nathan/.local/bin:/run/wrappers/bin:/run/current-system/sw/bin";
    };

    serviceConfig = {
      Type = "simple";
      User = "nathan";
      Group = "users";
      WorkingDirectory = "/home/nathan";
      ExecStart = "${t3codePkg}/bin/t3 serve --host 127.0.0.1 --port ${toString port}";
      Restart = "on-failure";
      RestartSec = 5;
    };
  };

  # Single-label *.l.nathan.gs and *.wg.nathan.gs names match the
  # internal-wildcard ACME cert. The .wg names resolve via blocky's
  # wg.nathan.gs wildcard record; the .l names are explicit aliases on
  # nhtpc in modules/home-network.nix.
  services.nginx.virtualHosts = {
    "t3-nhtpc.wg.nathan.gs" = {
      serverAliases = [ "t3-nhtpc.l.nathan.gs" ];
      forceSSL = true;
      useACMEHost = "internal-wildcard";
      extraConfig = config.homeNetwork.nginxLanOnly;
      locations."/" = {
        proxyPass = "http://127.0.0.1:${toString port}";
        proxyWebsockets = true;
      };
    };

    "t3-ndesk.wg.nathan.gs" = {
      serverAliases = [ "t3-ndesk.l.nathan.gs" ];
      forceSSL = true;
      useACMEHost = "internal-wildcard";
      extraConfig = config.homeNetwork.nginxLanOnly;
      locations."/" = {
        proxyPass = "http://${ndeskIp}:${toString port}";
        proxyWebsockets = true;
      };
    };
  };
}
