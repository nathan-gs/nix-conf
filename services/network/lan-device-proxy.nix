{ config, lib, ... }:
let
  # LAN devices whose web UI should also be reachable over WireGuard.
  #
  # *.wg.nathan.gs is a wildcard to nhtpc itself (services/blocky.nix), and
  # WireGuard peers are NAT'd out through nhtpc, so a peer cannot address a
  # device by its LAN name. nhtpc reverse-proxies <name>.wg.nathan.gs to the
  # device's reservation instead. The LAN link stays direct
  # (http://<name>.l.nathan.gs:<port>/), so only the .wg. name is served here.
  #
  # Plain HTTP: the device UIs are HTTP-only, so the source ACL (nginxLanOnly)
  # is the gate, same as z2m. Linked from the Maintenance dashboard
  # (smarthome/dashboards/maintenance.yaml).
  #
  # port: where the device serves its UI (both SmartGateways readers use 82,
  # not 80). The WG name is served on plain :80 so the link needs no port.
  # auth: HTTP basic-auth login the device demands; nginx injects it so the
  # link opens without a prompt. Trusted sources only, see above.
  sgAuth = config.secrets.smartgateways.web;
  proxied = [
    { name = "wtw-itho"; port = 80; }
    { name = "smartgatewayp1"; port = 82; auth = sgAuth; }
    { name = "smartgatewaywater"; port = 82; auth = sgAuth; }
  ];

  devices = config.homeNetwork.devices;
  ipOf = name:
    let d = lib.findFirst (d: d.name == name) null devices;
    in if d == null then throw "lan-device-proxy: ${name} is not in home-network.nix" else d.ip;

  # Pure-Nix base64 for printable ASCII (nixpkgs lib has none and nginx needs
  # the header pre-encoded). Avoids an eval-time derivation for one string.
  base64 = s:
    let
      tbl = lib.stringToCharacters "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
      printable = lib.stringToCharacters " !\"#$%&'()*+,-./0123456789:;<=>?@ABCDEFGHIJKLMNOPQRSTUVWXYZ[\\]^_`abcdefghijklmnopqrstuvwxyz{|}~";
      ord = c:
        let i = lib.lists.findFirstIndex (x: x == c) null printable;
        in if i == null then throw "base64: only printable ASCII is supported" else 32 + i;
      bytes = map ord (lib.stringToCharacters s);
      n = builtins.length bytes;
      at = i: if i < n then builtins.elemAt bytes i else 0;
      chunk = i:
        let
          v = at i * 65536 + at (i + 1) * 256 + at (i + 2);
          c = k: builtins.elemAt tbl (lib.mod (v / k) 64);
        in c 262144 + c 4096 + (if i + 1 < n then c 64 else "=") + (if i + 2 < n then c 1 else "=");
    in lib.concatMapStrings chunk (lib.genList (k: 3 * k) ((n + 2) / 3));

  vhost = { name, port, auth ? null }:
    lib.nameValuePair "${name}.wg.nathan.gs" {
      extraConfig = config.homeNetwork.nginxLanOnly;
      locations."/" = {
        proxyPass = "http://${ipOf name}:${toString port}";
        proxyWebsockets = true; # the Itho add-on frontend uses a websocket
        extraConfig = lib.optionalString (auth != null) ''
          proxy_set_header Authorization "Basic ${base64 "${auth.user}:${auth.password}"}";
        '';
      };
    };
in
{
  services.nginx.virtualHosts = lib.listToAttrs (map vhost proxied);
}
