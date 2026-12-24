{
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";
    nixpkgs-unstable.url = "github:NixOS/nixpkgs/nixpkgs-unstable";
    secrets = {
      url = "git+file:///etc/nixos/secrets";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    photoprism-slideshow = {
      url = "github:nathan-gs/photoprism-slideshow";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    nixos-vscode-server = {
      url = "github:nix-community/nixos-vscode-server";
    };
  };

  outputs = { self, nixpkgs, nixpkgs-unstable, secrets, photoprism-slideshow, nixos-vscode-server, ... }:
    let
      overlay = final: prev: { nixpkgs-unstable = import nixpkgs-unstable { inherit (prev.stdenv.hostPlatform) system; inherit (prev) config; }; };
      overlayModule = ({ config, pkgs, ... }: { nixpkgs.overlays = [ overlay ]; });
      platformModule = { nixpkgs.hostPlatform = "x86_64-linux"; };
      pkgs = nixpkgs.legacyPackages.x86_64-linux;
      mkScriptTest = name: script:
        pkgs.runCommand "test-${name}" {
          nativeBuildInputs = [ pkgs.bash pkgs.jq pkgs.gawk pkgs.gnused pkgs.gnugrep pkgs.coreutils ];
        } ''
          cp -r ${self} src
          chmod -R u+w src
          bash src/tests/${script}
          touch $out
        '';

    in
    {
      checks.x86_64-linux = {
        ha-lib = pkgs.runCommand "test-ha-lib" { } ''
          echo ${pkgs.lib.escapeShellArg (import ./tests/test-ha-lib.nix { lib = nixpkgs.lib; })}
          touch $out
        '';
        ha-state-class = pkgs.runCommand "test-ha-state-class" { } ''
          echo ${pkgs.lib.escapeShellArg (import ./tests/test-ha-state-class.nix {
            lib = nixpkgs.lib;
            haConfig = self.nixosConfigurations.nhtpc.config.services.home-assistant.config;
          })}
          touch $out
        '';
        solar-forecast =
          let
            ha = import ./lib/ha.nix { lib = nixpkgs.lib; };
            mod = import ./smarthome/energy/solar/forecast.nix {
              config = { };
              lib = nixpkgs.lib;
              inherit pkgs ha;
            };
            tpl = builtins.head mod.services.home-assistant.config.template;
            varAct = builtins.elemAt tpl.actions 4;
            tplFile = pkgs.writeText "solar-forecast.j2" varAct.variables.solar_model;
          in
          pkgs.runCommand "test-solar-forecast" {
            nativeBuildInputs = [ (pkgs.python3.withPackages (ps: [ ps.jinja2 ])) ];
          } ''
            python3 ${./tests/test-solar-forecast.py} --template ${tplFile}
            touch $out
          '';
        network2mqtt = mkScriptTest "network2mqtt" "test-network2mqtt.sh";
        wireguard2mqtt = mkScriptTest "wireguard2mqtt" "test-wireguard2mqtt.sh";
        blocky-stats2mqtt = mkScriptTest "blocky-stats2mqtt" "test-blocky-stats2mqtt.sh";
        server-health2mqtt = mkScriptTest "server-health2mqtt" "test-server-health2mqtt.sh";
        photoprism-prioritize = mkScriptTest "photoprism-prioritize" "test-photoprism-prioritize.sh";
        photoprism-ha-auth = pkgs.runCommand "test-photoprism-ha-auth" {
          nativeBuildInputs = [ pkgs.python3 ];
        } ''
          cp -r ${self} src
          chmod -R u+w src
          python3 src/tests/test-photoprism-ha-auth.py
          touch $out
        '';
        nginx-config =
          let
            nginxCfg = self.nixosConfigurations.nhtpc.config.services.nginx;
            nginxPreStart = pkgs.writeText "nginx-pre-start" self.nixosConfigurations.nhtpc.config.systemd.services.nginx.preStart;
          in
          pkgs.runCommand "test-nginx-config" {
            nativeBuildInputs = [ nginxCfg.package pkgs.openssl pkgs.gnused pkgs.gnugrep ];
          } ''
            set -euo pipefail
            conf_path="$(grep -oE "/nix/store/[^' ]+-nginx\.conf" ${nginxPreStart} | head -n1)"
            test -n "$conf_path"

            mkdir -p "$TMPDIR/nginx" "$TMPDIR/log" "$TMPDIR/fail2ban"
            openssl req -x509 -newkey rsa:2048 -nodes \
              -keyout "$TMPDIR/key.pem" \
              -out "$TMPDIR/cert.pem" \
              -days 1 -subj "/CN=localhost" 2>/dev/null

            sed -E \
              -e "s#(listen [^;]*):80([ ;])#\1:8080\2#g" \
              -e "s#(listen [^;]*):443([ ;])#\1:8443\2#g" \
              -e "s#^http \\{#http {\n  access_log $TMPDIR/log/access.log;#" \
              -e "s#pid /run/nginx/nginx\.pid;#pid $TMPDIR/nginx/nginx.pid;#g" \
              -e "s#/var/log/nginx/#$TMPDIR/log/#g" \
              -e "s#/var/lib/acme/[^/]+/(fullchain|chain)\.pem#$TMPDIR/cert.pem#g" \
              -e "s#/var/lib/acme/[^/]+/key\.pem#$TMPDIR/key.pem#g" \
              -e "s#/var/lib/nginx-fail2ban/#$TMPDIR/fail2ban/#g" \
              "$conf_path" > "$TMPDIR/nginx.conf"

            nginx -p "$TMPDIR/nginx" -e "$TMPDIR/log/error.log" -c "$TMPDIR/nginx.conf" -t
            touch $out
          '';
      };

      nixosConfigurations = {
        nhtpc = nixpkgs.lib.nixosSystem {
          modules = [
            # Point this to your original configuration.
            ./computers/nhtpc.nix
            secrets.nixosModules.secrets
            photoprism-slideshow.nixosModules.photoprism-slideshow
            nixos-vscode-server.nixosModules.default
            overlayModule
            platformModule
          ];

          specialArgs.channels = { inherit nixpkgs nixpkgs-unstable; };
        };

        nnas = nixpkgs.lib.nixosSystem {
          modules = [
            # Point this to your original configuration.
            ./computers/nnas.nix
            secrets.nixosModules.secrets
            overlayModule
            platformModule
          ];
        };
      };
    };
}