# Edit this configuration file to define what should be installed on
# your system.  Help is available in the configuration.nix(5) man page
# and in the NixOS manual (accessible by running ‘nixos-help’).

{ config, lib, pkgs, modulesPath, ... }:

{
  imports =
    [ # Include the results of the hardware scan.
      (modulesPath + "/installer/scan/not-detected.nix")
      ../headless.nix
      ../system.nix
      ../low-ram.nix
      ../users.nix
      ../users-servers.nix
      ../software-servers.nix
      ../disks.nix
     ../apps/cloudflare-dyndns.nix
     #../services/smb.nix
     ../services/onedrive-schedule.nix
      ../gc.nix
      ../services/auto-upgrade.nix
      ../services/journal-upload.nix
      ../services/server-health2mqtt.nix
    ];

  # Health goes to the broker on nhtpc over WireGuard. This host had no health
  # reporting at all before (hw-health-report.nix is imported only by nhtpc),
  # which is backwards — the 8 TB SMR spinners live here.
  #
  # The intervals are deliberately slack: this box is underpowered, its data
  # disks are asleep most of the time, and the fast tier is the only one that
  # runs often (it reads /proc and /sys only, so it costs no IO).
  serverHealth2mqtt = {
    enable = true;
    broker = "nhtpc.wg";
    password = config.secrets.mqtt.users.server-health2mqtt.password;
    hostInterval = "10min";
    # disksInterval inherits the 30min default: a run costs nothing while the
    # disks sleep, and this box's disks sleep nearly all the time — a long
    # interval mostly meant missing the rare window when one is awake.
    hostExpireSeconds = 3600;

    # Root DOM (ata-SDV-32_987032400115) has carried 10 reallocated sectors
    # since at least 2026-09-13, with SMART overall still PASSED. Accept that
    # count so it is not a permanent alert, and alert the moment it grows —
    # on a 32 GB DOM holding root, 11 means replace it.
    #
    # The sensor still reports the real number; only the problem threshold
    # moves. Per-serial, so the two Seagates here still alert from 0.
    baselineReallocated."987032400115" = 10;
  };

  # Follower: never runs `nix flake update` (nhtpc is the leader). nhtpc pushes
  # the repos after its own upgrade; this host then builds and switches itself
  # at 05:00/05:45 from whatever flake.lock it finds, and mails its own
  # failures. nhtpc does not switch us — see autoUpgrade.syncRemotes.
  autoUpgrade.updateFlake = false;

  # Root is a 32 GB DOM whose ext4 inode table is fixed at mkfs (~1.9M) and
  # cannot grow. Flake systems pin the whole nixpkgs tree from
  # /etc/nix/registry.json, ~90k inodes per generation, and auto-optimise-store
  # is off so those copies do not share inodes. gc.nix keeps 14 days, which on
  # this host is ~14 full nixpkgs checkouts — the table hit 100% on 2026-10-09
  # with 6 GB of blocks still free.
  #
  # GC runs nightly, before the 05:00 upgrade. Four days of generations plus
  # the one the upgrade is about to add stays near half the inode table.
  # grub.configurationLimit in gc.nix is already 5, so the boot menu never
  # offered the generations this drops.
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
 #       "apps"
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
    options = ["noatime" "discard" ];
  };

  # No disk swap: zram only (low-ram.nix, 40% of RAM).
  #
  # Swap used to live on -part2 of the root DOM, which is the flash module now
  # carrying 10 reallocated sectors. Paging onto a small DOM is write
  # amplification aimed squarely at the one device whose failure takes this
  # host down, and it was barely earning its keep — 0.6% used in steady state.
  #
  # There is nowhere else to put it: the data array is multi-device btrfs
  # (RAID1), and btrfs does not support swapfiles on multi-device filesystems.
  # So this is a removal, not a move, and it is a real trade-off: under memory
  # starvation the OOM killer now fires instead of the box thrashing the DOM.
  # That is arguably the better failure — a starvation episode is what produced
  # the ~9400 btrfs device errors, and thrashing swap only prolongs it.
  #
  # -part2 is left in place on the disk, unused; reclaim it if the DOM is ever
  # replaced (see baselineReallocated above).
  swapDevices = [ ];

  # Use the GRUB 2 boot loader.
  boot.loader.grub.enable = true;
  
  networking.interfaces.enp1s0.useDHCP = true;
  # Second NIC unused — skip DHCP chatter.
  networking.interfaces.enp2s0.useDHCP = false;
  

 networking = {
    hostName = "nnas"; # Define your hostname.
    
    enableIPv6 = false;
    resolvconf.dnsSingleRequest = true;

    # No local SMB/Syncthing/etc. SSH (22) comes from services/ssh.nix.
    firewall = {
      enable = true;
      allowPing = true;
      allowedTCPPorts = [ ];
      allowedUDPPorts = [ ];
    };

  };
  
  # NOT YET APPLIED: router is being replaced and its built-in WG (endpoint
  # h.nathan.gs:58578, peer "home") will stop working. This switches nnas to
  # peer directly with nhtpc, which now runs the WG server itself (port
  # 51820, forwarded on the new router). Only switch this in once the router
  # swap has happened — until then the old fritzbox WG is still what's live.
  networking.wireguard.interfaces.wg0 = {
    ips = [ "10.73.221.2/24" ];
    privateKey = config.secrets.wireguard.nnas.private;

    peers = [
      {
        name = "nhtpc";
        publicKey = config.secrets.wireguard.nhtpc.public;
        presharedKey = config.secrets.wireguard.nnas.preshared;
        # nhtpc's wg0 address only; only nhtpc talks to nnas, no need to
        # route the rest of the LAN through the tunnel.
        allowedIPs = [ "10.73.221.1/32" ];
        endpoint = "h.nathan.gs:51820";
        persistentKeepalive = 25;
        # Was 60s; less DNS under load. Keepalive holds the tunnel.
        dynamicEndpointRefreshSeconds = 300;
      }
    ];
  };

  # Allow nhtpc media-rsync (services/media-rsync.nix) and auto-upgrade repo
  # push (services/auto-upgrade.nix) to connect as nathan, restricted via
  # forced command so a compromised nhtpc cannot get a shell on nnas.
  users.users.nathan.openssh.authorizedKeys.keys =
    let
      nhtpcBackupCommand = pkgs.writeShellScript "nhtpc-backup-ssh-cmd" ''
        set -euo pipefail
        set -f # disable pathname expansion

        cmd="''${SSH_ORIGINAL_COMMAND:-}"

        case "$cmd" in
          "git-receive-pack '/etc/nixos/secrets'"|"git-receive-pack /etc/nixos/secrets")
            exec ${pkgs.gitMinimal}/bin/git-receive-pack /etc/nixos/secrets
            ;;
          "git-receive-pack '/etc/nixos/nix-conf'"|"git-receive-pack /etc/nixos/nix-conf")
            exec ${pkgs.gitMinimal}/bin/git-receive-pack /etc/nixos/nix-conf
            ;;
          "git -C /etc/nixos/secrets config receive.denyCurrentBranch updateInstead &&"*"git -C /etc/nixos/nix-conf config receive.denyCurrentBranch updateInstead")
            ${pkgs.gitMinimal}/bin/git -C /etc/nixos/secrets config receive.denyCurrentBranch updateInstead
            exec ${pkgs.gitMinimal}/bin/git -C /etc/nixos/nix-conf config receive.denyCurrentBranch updateInstead
            ;;
          "rsync --server "*)
            if [[ "$cmd" == *[";&|\`\$<>()'\""]* || "$cmd" == *".."* ]]; then
              echo "nhtpc-backup: rejected unsafe rsync command" >&2
              exit 1
            fi
            read -r -a args <<< "$cmd"
            for arg in "''${args[@]}"; do
              case "$arg" in
                --files-from*|--exclude-from*|--include-from*|--log-file*|--temp-dir*|--backup-dir*|--config*)
                  echo "nhtpc-backup: rejected rsync option $arg" >&2
                  exit 1
                  ;;
              esac
            done
            n=''${#args[@]}
            if (( n < 4 )) || [[ "''${args[$((n - 2))]}" != "." ]] || [[ "''${args[$((n - 1))]}" != "/media/media" && "''${args[$((n - 1))]}" != "/media/media/" ]]; then
              echo "nhtpc-backup: rsync target must be /media/media/" >&2
              exit 1
            fi
            exec ${pkgs.rsync}/bin/rsync "''${args[@]:1}"
            ;;
          *)
            echo "nhtpc-backup: command not allowed" >&2
            exit 1
            ;;
        esac
      '';
    in
    [
      "restrict,command=\"${nhtpcBackupCommand}\" ${config.secrets.ssh.nhtpc-backup.pub}"
    ];

  # The NixOS release to be compatible with for stateful data such as databases.
  system.stateVersion = "20.09";

  services.cloudflare-dyndns-nathan = {
    enable = true;
    authEmail = config.secrets.cloudflare.authEmail;
    authKey = config.secrets.cloudflare.authKey;
    zoneId = config.secrets.cloudflare.zoneId;
    recordId = config.secrets.cloudflare.nnas.recordId;
    recordName = config.secrets.cloudflare.nnas.recordName;
  };   

  boot.initrd.availableKernelModules = [ "uhci_hcd" "ehci_pci" "ahci" "xhci_pci" "usb_storage" "sd_mod" ];
  boot.initrd.kernelModules = [ ];
  boot.extraModulePackages = [ ];

  # Super-I/O fan + sensor chip. This box is a Thecus N-series on Intel's
  # "Milstead Platform / Granite Well" board, which carries an IT8728F at 0x290.
  # Loading it87 gives fan tachometers and three board temperatures on top of
  # coretemp — worth having by itself, since server-health2mqtt ships every
  # hwmon temp and fan as attributes.
  boot.kernelModules = [ "it87" ];

  # Without this the driver refuses PWM control outright:
  #   it87: Found IT8728F chip at 0x290, revision 1
  #   it87 it87.656: Detected broken BIOS defaults, disabling PWM interface
  # With it:
  #   it87 it87.656: Reconfiguring PWM to active high polarity
  # This is the documented setting for this hardware — see
  # https://wiki.debian.org/InstallingDebianOn/Thecus/N2800 ("set it87's
  # fix_pwm_polarity option to 1"). The kernel still labels the option
  # DANGEROUS, and on this board that is not theoretical: see the unit below.
  boot.extraModprobeConfig = ''
    options it87 fix_pwm_polarity=1
  '';

  # MUST ship with the modprobe option above — never one without the other.
  #
  # Taking PWM control away from the BIOS means the chip's PWM registers decide
  # the fan speed, and on load they hold a low value. Measured on 2026-09-13,
  # immediately after `modprobe it87 fix_pwm_polarity=1`:
  #
  #   t+1s  3497 RPM      <- BIOS had been holding ~3350
  #   t+3s   962 RPM
  #   t+5s   601 RPM      <- still falling
  #
  # i.e. the fan spins down towards stop within seconds of the driver taking
  # over. On a box with three disks, one fan and ~7 C of thermal headroom that
  # is far worse than the stalls this was meant to help. Writing pwm*=255
  # recovered it to ~3900 RPM within two seconds.
  #
  # So this unit exists to guarantee a safe duty cycle the moment the driver is
  # in charge. It is deliberately a dumb static maximum rather than a fan curve:
  # a userspace control loop that dies, hangs or gets OOM-killed leaves the fan
  # at whatever it last wrote, which on this chip trends towards stopped. Full
  # speed has no failure mode worse than noise, and this machine sits in a
  # cupboard at the other site.
  #
  # Honest note on the payoff: at idle, going from the BIOS's ~3350 RPM to ~3900
  # RPM moved the CPU only 52-55 C -> 51-54 C, and the board sensors did not
  # move at all (45/47/39 C). Roughly 1 C for 16% more fan. The cooling looks
  # airflow-path limited rather than fan-speed limited, which points at the
  # second, *empty* fan header on this board (fan1 reads 0 RPM with
  # fan1_alarm=1) as the change that would actually add headroom. Keep this unit
  # for the safety guarantee regardless; do not expect it to fix the thermal
  # threshold storm on its own.
  systemd.services.it87-fan-safe = {
    description = "Set IT8728F fans to a safe duty cycle (see comment in nnas.nix)";
    wantedBy = [ "multi-user.target" ];
    after = [ "systemd-modules-load.service" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      # If this unit does not run, the fan sits near stop — so keep retrying
      # rather than giving up after one attempt.
      Restart = "on-failure";
      RestartSec = "5s";
    };
    script = ''
      set -eu

      # The hwmon device may not exist the instant systemd-modules-load returns,
      # so wait for it instead of racing it. Failing here is not cosmetic: the
      # fan is already spun down by the time we get to run.
      found=0
      for _ in $(seq 1 30); do
        for h in /sys/class/hwmon/hwmon*; do
          [ -r "$h/name" ] || continue
          [ "$(cat "$h/name")" = "it8728" ] || continue
          found=1
          for n in 1 2 3; do
            # 1 = manual duty control; 255 = full. Order matters: enable, then duty.
            [ -w "$h/pwm''${n}_enable" ] && echo 1   > "$h/pwm''${n}_enable" || true
            [ -w "$h/pwm''${n}" ]        && echo 255 > "$h/pwm''${n}"        || true
          done
          echo "it87-fan-safe: set $h pwm1-3 to manual/255 (fan$(cat "$h/fan3_input" 2>/dev/null || echo "?") RPM)"
        done
        [ "$found" = 1 ] && break
        sleep 1
      done

      if [ "$found" = 0 ]; then
        echo "it87-fan-safe: no it8728 hwmon after 30s — fan may be at minimum, check it87" >&2
        exit 1
      fi
    '';
  };

  # EXPERIMENT (2026-09-13) — remove if it does not help, see below for how to judge.
  #
  # After vm.compaction_proactiveness=0 killed the compaction-driven lockups
  # (verified: compact_daemon_wake / compact_stall / pgmigrate_success all stayed
  # at 0 through a full onedrive run), nnas still stalled 20-25 s — but via a
  # different path: RCU/timer starvation rather than page migration.
  #
  #   rcu: INFO: rcu_preempt detected stalls on CPUs/tasks: 1-...0
  #   rcu: rcu_preempt kthread timer wakeup didn't happen for 22070 jiffies!
  #   rcu:         Possible timer handling issue on cpu=1
  #   watchdog: BUG: soft lockup - CPU#1 stuck for 25s!
  #
  # Every occurrence names CPU#1, with victims that are merely whatever ran
  # there (systemctl in exit_mmap, journalctl and nsncd in an IPI handler).
  # This box is a 2-core/4-thread in-order Atom D2701 where cpu0+cpu1 are HT
  # siblings of core 0 and cpu2+cpu3 of core 1 — so CPU#1 shares execution
  # resources with CPU#0, which carries a thermal-interrupt storm measured at
  # ~316/s (TRM in /proc/interrupts, all on CPU0). Temperatures are fine at
  # 65-70 C against a 100 C crit and core_throttle_count is 0, so nothing is
  # actually throttling; the threshold interrupt just fires continuously,
  # plausibly because the kernel cannot read TjMax on this CPU ("platform
  # coretemp.0: Unable to read TjMax from CPU 0" at boot) and there are no ACPI
  # thermal zones at all. The 0x19B/0x19C thermal MSRs return EIO here, so that
  # could not be confirmed directly.
  #
  # nosmt drops the two siblings, leaving 2 physical cores, so one thread can no
  # longer starve the other. Ruled out first, by counters rather than argument:
  # compaction (all zero), memory pressure (memory PSI avg300=0.03, cgroup
  # reclaim absorbed it, pgscan_direct=0), C-states (only POLL and C1E at 10 us
  # exit latency), intel_powerclamp (cur_state=0) and thermal throttling.
  #
  # Trade-off: 4 logical CPUs become 2. HT on an in-order Atom buys maybe
  # 20-30% throughput, so expect the onedrive sync to run somewhat longer in
  # exchange for worst-case latency. Judge it on the next onedrive run:
  #   journalctl -k | grep -cE "soft lockup|rcu_preempt detected stalls"
  # If that is still non-zero, SMT was not the mechanism — drop this parameter
  # again rather than leaving a halved CPU count in place for nothing.
  boot.kernelParams = [ "nosmt" ];
  
  # Use the GRUB 2 boot loader.
  boot.loader.grub.memtest86.enable = true;
  boot.loader.grub.device = "/dev/disk/by-id/ata-SDV-32_987032400115";

  boot.blacklistedKernelModules = [ 
    "gma500_gfx"
  ];

}
