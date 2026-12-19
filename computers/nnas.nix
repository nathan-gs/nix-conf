# Edit this configuration file to define what should be installed on
# your system.  Help is available in the configuration.nix(5) man page
# and in the NixOS manual (accessible by running ‘nixos-help’).

{ config, lib, pkgs, modulesPath, ... }:

{
  imports = [
    # Include the results of the hardware scan.
    (modulesPath + "/installer/scan/not-detected.nix")
    ./nnas-hardware.nix

    # Shared profiles & custom modules
    ../modules/disks.nix
    ../modules/cloudflare-dyndns.nix
    ../profiles/system.nix
    ../profiles/low-ram.nix
    ../profiles/users.nix
    ../profiles/base-packages.nix
    ../profiles/gc.nix

    # Services
    ../services/ops/auto-upgrade.nix
    ../services/ops/backup-receiver.nix
    ../services/ops/onedrive.nix
    ../services/monitoring/journal-upload.nix
    ../services/monitoring/server-health2mqtt.nix
    #../services/smb.nix
  ];

  # Scheduled oneshot download-only sync (avoids a permanent --monitor daemon on Atom + SMR).
  services.onedriveNathan.mode = "scheduled";

  # Health goes to the broker on nhtpc over WireGuard.
  # Intervals are deliberately slack: this box is underpowered, its data disks
  # are asleep most of the time, and the fast tier reads /proc and /sys only.
  serverHealth2mqtt = {
    enable = true;
    broker = "nhtpc.wg";
    password = config.secrets.mqtt.users.server-health2mqtt.password;
    hostInterval = "10min";
    hostExpireSeconds = 3600;

    # Root DOM (ata-SDV-32_987032400115) has carried 10 reallocated sectors
    # since at least 2026-09-13, with SMART overall still PASSED. Accept that
    # count so it is not a permanent alert, and alert the moment it grows —
    # on a 32 GB DOM holding root, 11 means replace it.
    baselineReallocated."987032400115" = 10;
  };

  # Follower: never runs `nix flake update` (nhtpc is the leader). nhtpc pushes
  # the repos after its own upgrade; this host then builds and switches itself
  # at 05:00/05:45 from whatever flake.lock it finds, and mails its own failures.
  autoUpgrade.updateFlake = false;

  # Root is a 32 GB DOM whose ext4 inode table is fixed at mkfs (~1.9M) and
  # cannot grow. GC runs nightly, keeping 4 days of generations.
  nix.gc.dates = lib.mkForce "daily";
  nix.gc.options = lib.mkForce "--delete-older-than 4d";

  disks = {
    root = "ata-SDV-32_987032400115";
    data = [
      "ata-ST8000DM004-2CX188_ZCT3QSTM"
      "ata-ST8000DM004-2CX188_ZCT3R4CQ"
    ];
    # Root 32 GB DOM/SSD (ata-SDV-32) does not support Offline or Self-Testing
    # (-o on / -s ...), so monitor attributes/temps only.
    smartd.rootDiskOptions = "-a -f -p -t -n standby,q -W 4,45,50";

    btrfs = {
      volumes = [
        "documents"
        "media"
        "archive"
        # "apps"
      ];
      # Weaker/busier box than nhtpc; keep scrub gentler so it doesn't
      # starve wg0/ssh again.
      scrubLimit = "30M";
      # Two weeks after nhtpc (the 8th): never scrub both hosts at once.
      scrubStartAt = "*-*-22 23:00:00";
      snapshots = {
        monthly.volumes = [
          "documents"
          "archive"
        ];
      };
    };
  };

  fileSystems."/" = {
    device = "/dev/disk/by-id/ata-SDV-32_987032400115-part1";
    fsType = "ext4";
    options = [ "noatime" "discard" ];
  };

  # No disk swap: zram only (profiles/low-ram.nix, 40% of RAM) to spare the
  # 32 GB root DOM from write amplification. -part2 is left unused on disk.
  swapDevices = [ ];

  # Use the GRUB 2 boot loader.
  boot.loader.grub = {
    enable = true;
    memtest86.enable = true;
    device = "/dev/disk/by-id/ata-SDV-32_987032400115";
  };

  networking = {
    hostName = "nnas";
    enableIPv6 = false;
    resolvconf.dnsSingleRequest = true;

    interfaces.enp1s0.useDHCP = true;
    # Second NIC unused — skip DHCP chatter.
    interfaces.enp2s0.useDHCP = false;

    # No local SMB/Syncthing/etc. SSH (22) comes from services/ops/ssh.nix.
    firewall = {
      enable = true;
      allowPing = true;
      allowedTCPPorts = [ ];
      allowedUDPPorts = [ ];
    };

    # Site-to-site WireGuard tunnel directly to nhtpc (services/network/wireguard.nix).
    wireguard.interfaces.wg0 = {
      ips = [ "${config.homeNetwork.wgHosts.nnas}/24" ];
      privateKey = config.secrets.wireguard.nnas.private;

      peers = [
        {
          name = "nhtpc";
          publicKey = config.secrets.wireguard.nhtpc.public;
          presharedKey = config.secrets.wireguard.nnas.preshared;
          # nhtpc's wg0 address only; only nhtpc talks to nnas, no need to
          # route the rest of the LAN through the tunnel.
          allowedIPs = [ "${config.homeNetwork.wgHub.ip}/32" ];
          endpoint = "h.nathan.gs:51820";
          persistentKeepalive = 25;
          # Was 60s; less DNS under load. Keepalive holds the tunnel.
          dynamicEndpointRefreshSeconds = 300;
        }
      ];
    };
  };

  services.cloudflare-dyndns-nathan = {
    enable = true;
    authEmail = config.secrets.cloudflare.authEmail;
    authKey = config.secrets.cloudflare.authKey;
    zoneId = config.secrets.cloudflare.zoneId;
    recordId = config.secrets.cloudflare.nnas.recordId;
    recordName = config.secrets.cloudflare.nnas.recordName;
  };

  # The NixOS release to be compatible with for stateful data such as databases.
  system.stateVersion = "20.09";
}
