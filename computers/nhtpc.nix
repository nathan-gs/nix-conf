# Edit this configuration file to define what should be installed on
# your system.  Help is available in the configuration.nix(5) man page
# and in the NixOS manual (accessible by running ‘nixos-help’).

{ config, pkgs, modulesPath, ... }:

{
  imports = [
    # Include the results of the hardware scan.
    (modulesPath + "/installer/scan/not-detected.nix")

    # Shared profiles & custom modules
    ../modules/disks.nix
    ../modules/cloudflare-dyndns.nix
    ../profiles/system.nix
    ../profiles/users.nix
    ../profiles/base-packages.nix
    ../profiles/dev-packages.nix
    ../profiles/powersave.nix
    ../profiles/gc.nix

    # Network
    ../services/network/fail2ban.nix
    ../services/network/nginx.nix
    ../services/network/blocky.nix
    ../services/network/lan-device-proxy.nix
    ../services/network/dhcp.nix
    ../services/network/wireguard.nix

    # Monitoring
    ../services/monitoring/hw-health-report.nix
    ../services/monitoring/server-health2mqtt.nix
    ../services/monitoring/wireguard2mqtt.nix
    ../services/monitoring/network2mqtt.nix
    ../services/monitoring/journal-remote.nix

    # Ops & backups
    ../services/ops/auto-upgrade.nix
    ../services/ops/mariadb.nix
    ../services/ops/media-rsync.nix
    ../services/ops/onedrive.nix
    ../services/ops/t3code.nix
    ../services/ops/vscode-server.nix

    # Media & web apps
    ../services/media/photoprism.nix
    ../services/media/photoprism-ha-auth.nix
    ../services/media/photoprism-face-tagger.nix
    ../services/media/komga.nix
    ../services/media/jellyfin.nix
    ../services/media/matomo.nix

    # Smarthome
    ../smarthome.nix
    ../services/smarthome/sos2mqtt.nix
    ../services/smarthome/pylontech2mqtt.nix

    # Inactive / optional services
    ../services/nzb.nix
    #../services/plex.nix
    #../services/vscode.nix
    #../services/autogenstudio.nix
    #../services/smb.nix
    #../services/ollama.nix
    # ngo deleted -> no remote build clients; nixdist trusted-user removed.
    #../services/remote-build-host.nix
  ];

  # Broker is local here.
  serverHealth2mqtt = {
    enable = true;
    password = config.secrets.mqtt.users.server-health2mqtt.password;
  };

  # nhtpc is the WireGuard hub, so it is the only host that can see peer state.
  # Only nnas alerts: it is the site-to-site link that carries the offsite
  # backup, journal upload and auto-upgrade push, so a quiet one is a real
  # fault. The phones, the tablet and the laptop roam — they are reported but never alert.
  wireguard2mqtt = {
    enable = true;
    password = config.secrets.mqtt.users.wireguard2mqtt.password;
    alwaysOnPeers = [ "nnas" ];
  };

  # Leader: sole `nix flake update` + commit; then push the repos to nnas, which
  # builds and switches itself on its own timer.
  # After switch, wait for smarthome stack; rollback generation if still unhealthy.
  autoUpgrade = {
    updateFlake = true;
    syncRemotes = [
      { host = "nnas.wg"; flakeAttr = "nnas"; }
    ];
    # nhtpc is the only host running nginx, and the only one that may commit,
    # so it owns the refresh of the Cloudflare trust list (services/network/nginx.nix).
    cloudflareIpsFile = "data/cloudflare-ips.nix";
    healthCheck = {
      enable = true;
      units = [
        "home-assistant.service"
        "ebusd.service"
        "mosquitto.service"
        "zigbee2mqtt.service"
      ];
      httpProbes = [
        { url = "http://127.0.0.1:8123/"; } # Home Assistant UI
        { url = "http://127.0.0.1:${toString config.services.zigbee2mqtt.settings.frontend.port}/"; } # Zigbee2MQTT frontend
      ];
      # HA package upgrades often need several minutes to become ready.
      timeoutSec = 600;
      intervalSec = 15;
      rollback = true;
    };
  };

  # Use the systemd-boot EFI boot loader.
  boot.loader.systemd-boot.enable = true;
  boot.loader.systemd-boot.memtest86.enable = true;

  boot.loader.efi.canTouchEfiVariables = true;

  boot.kernelParams = [
    "quiet"
    "splash"
    "apm=power_off"
    "acpi=force"
  ];

  boot.initrd.availableKernelModules = [ "xhci_pci" "ahci" "nvme" "usb_storage" "usbhid" "sd_mod" ];
  boot.kernelModules = [ "kvm-intel" "coretemp" "nct6775" ];

  hardware.cpu.intel.updateMicrocode = true;

  networking.hostName = "nhtpc"; # Define your hostname.
  networking.wireless.enable = false; # Enables wireless support via wpa_supplicant.

  disks = {
    root = "nvme-CT1000P5PSSD8_221036718144";
    data = [
      "ata-ST5000LM000-2AN170_WCJ0NK0L"
      "ata-ST5000LM000-2AN170_WCJ19YAA" #-- priority: SMART long + surface scan, then btrfs replace of WD (see /tmp/drive-tests/WCJ19-PRIORITY.txt)
      "ata-ST5000LM000-2AN170_WCJ1WXQ7"
      # "ata-WDC_WD50NPJZ-00CBYT0_WD-WX22A93FCD83" # failing media; replace with WCJ19YAA when tests green
    ];
    smartd.rootDiskOptions = "-a -f -p -t -o on -n standby,q -s (S/../.././02|L/../../6/03) -W 4,45,50";

    btrfs = {
      volumes = [
        "documents"
        "media"
        "archive"
      ];
      snapshots = {
        monthly.volumes = [
          "documents"
          "archive"
        ];
      };
    };
  };

  fileSystems."/" = {
    device = "/dev/disk/by-label/nixos";
    fsType = "ext4";
    options = [ "noatime" ];
  };

  services.fstrim.enable = true;

  fileSystems."/boot" = {
    device = "/dev/disk/by-label/boot";
    fsType = "vfat";
    options = [ "umask=0077" ];
  };

  swapDevices = [
    { device = "/dev/disk/by-label/swap"; }
  ];

  nix.settings.max-jobs = 2;
  nix.settings.cores = 2;

  # eno1 is static: nhtpc runs the LAN's DHCP server (services/network/dhcp.nix)
  # and can't be a DHCP client of itself.
  networking.useDHCP = false;
  networking.interfaces.eno1 = {
    useDHCP = false;
    ipv4.addresses = [
      { address = "192.168.0.2"; prefixLength = 24; }
    ];
  };
  networking.defaultGateway = "192.168.0.1";
  networking.nameservers = [ "127.0.0.1" ]; # blocky
  # eno1 is static, not a DHCP client, so it never gets the domain-search
  # suffix kea hands out to everyone else — set it explicitly here too.
  networking.search = [ "l.nathan.gs" ];
  # enp1s0 is unplugged; keep DHCP disabled (inherited from networking.useDHCP = false)
  # to avoid 30s carrier-wait timeouts at boot.

  services.cloudflare-dyndns-nathan = {
    enable = true;
    authEmail = config.secrets.cloudflare.authEmail;
    authKey = config.secrets.cloudflare.authKey;
    zoneId = config.secrets.cloudflare.zoneId;
    recordId = config.secrets.cloudflare.nhtpc.recordId;
    recordName = config.secrets.cloudflare.nhtpc.recordName;
  };

  hardware.bluetooth.enable = true;

  # This value determines the NixOS release from which the default
  # settings for stateful data, like file locations and database versions
  # on your system were taken. It's perfectly fine and recommended to leave
  # this value at the release version of the first install of this system.
  system.stateVersion = "20.09"; # Did you read the comment?
}
