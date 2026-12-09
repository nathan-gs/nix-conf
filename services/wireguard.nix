{ config, pkgs, lib, ... }:
{
  # WireGuard hub (nhtpc). Replaces the fritzbox's built-in WG (router being
  # replaced with one that can't do WG). Port must be forwarded from the
  # router to nhtpc's LAN IP on UDP 51820 (chosen to differ from the
  # fritzbox's old port 58578).
  #
  # Alternate WAN ports for restrictive firewalls (UDP 443 and UDP 53):
  # the router rejects multiple forwards to the same internal port, so it
  # forwards them to 51821/51822 here and forwardPorts DNATs them to
  # 192.168.0.2:51820 in PREROUTING (so allowedUDPPorts = [ 51820 ] covers
  # all of them, and blocky on local UDP 53 is untouched).
  #
  # nnas + nphone/nlaptop/fphone/ntab all live on the same 10.73.221.0/24 WG
  # subnet, NATed out to the LAN/internet via nhtpc. Only nhtpc talks to
  # nnas (no other LAN host needs to reach it), so it doesn't need a
  # LAN-shaped address or proxy-ARP — hosts.nix/media-rsync/auto-upgrade
  # address it via the "nnas.wg" name, updated to its new WG IP.
  networking.firewall.allowedUDPPorts = [ 51820 ];

  networking.nat = {
    enable = true;
    externalInterface = "eno1";
    internalInterfaces = [ "wg0" ];

    # Router forwards WAN UDP 443 -> 192.168.0.2:51821 and WAN UDP 53 -> 192.168.0.2:51822.
    forwardPorts = [
      { sourcePort = 51821; proto = "udp"; destination = "192.168.0.2:51820"; }
      { sourcePort = 51822; proto = "udp"; destination = "192.168.0.2:51820"; }
    ];

    # Do not route the LAN. ip_forward is on for WireGuard, and without
    # this the forward chain falls through to ACCEPT: a client told to use
    # nhtpc as its gateway (the internet = false reservations in
    # services/dhcp.nix) would be forwarded straight back out eno1, original
    # source address, and the Technicolor would NAT it.
    #
    # This hook runs after the wg0→eno1 accept and the ESTABLISHED,RELATED
    # accept, and before the chain is attached to FORWARD. INPUT is
    # untouched, so DHCP, DNS and MQTT to this host still match nixos-fw.
    # WireGuard return traffic is ESTABLISHED and is accepted first.
    # Also isolate nnas (10.73.221.2, offsite) from forwarding anywhere: it
    # only talks to nhtpc itself (INPUT/OUTPUT: SSH, MQTT, journal-remote),
    # never to the home LAN or other WG peers. Inserted at position 1 so it
    # runs before the wg0→eno1 ACCEPT rule added by internalInterfaces.
    extraCommands = ''
      iptables -w -t filter -I nixos-filter-forward 1 -i wg0 -s 10.73.221.2 -j DROP
      iptables -w -t filter -A nixos-filter-forward -i eno1 -j DROP
    '';
  };

  networking.wireguard.interfaces.wg0 = {
    ips = [ "10.73.221.1/24" ];
    listenPort = 51820;
    privateKey = config.secrets.wireguard.nhtpc.private;

    peers = [
      {
        name = "nnas";
        publicKey = config.secrets.wireguard.nnas.public;
        presharedKey = config.secrets.wireguard.nnas.preshared;
        allowedIPs = [ "10.73.221.2/32" ];
      }
      {
        name = "nphone";
        publicKey = config.secrets.wireguard.nphone.public;
        presharedKey = config.secrets.wireguard.nphone.preshared;
        allowedIPs = [ "10.73.221.10/32" ];
      }
      {
        name = "nlaptop";
        publicKey = config.secrets.wireguard.nlaptop.public;
        presharedKey = config.secrets.wireguard.nlaptop.preshared;
        allowedIPs = [ "10.73.221.11/32" ];
      }
      {
        name = "fphone";
        publicKey = config.secrets.wireguard.fphone.public;
        presharedKey = config.secrets.wireguard.fphone.preshared;
        allowedIPs = [ "10.73.221.12/32" ];
      }
      {
        name = "ntab";
        publicKey = config.secrets.wireguard.ntab.public;
        presharedKey = config.secrets.wireguard.ntab.preshared;
        allowedIPs = [ "10.73.221.13/32" ];
      }
    ];
  };
}
