# Hardware-specific kernel, Super-I/O fan safety, and Atom D2701 quirks for nnas
# (Thecus N-series on Intel "Milstead Platform / Granite Well" board).
{ ... }:

{
  boot.initrd.availableKernelModules = [ "uhci_hcd" "ehci_pci" "ahci" "xhci_pci" "usb_storage" "sd_mod" ];
  boot.initrd.kernelModules = [ ];
  boot.extraModulePackages = [ ];

  # Super-I/O fan + sensor chip: IT8728F at 0x290.
  # Loading it87 gives fan tachometers and three board temperatures on top of
  # coretemp — worth having by itself, since server-health2mqtt ships every
  # hwmon temp and fan as attributes.
  boot.kernelModules = [ "it87" ];

  # Without this the driver refuses PWM control outright:
  #   it87: Found IT8728F chip at 0x290, revision 1
  #   it87 it87.656: Detected broken BIOS defaults, disabling PWM interface
  # With it:
  #   it87 it87.656: Reconfiguring PWM to active high polarity
  # See https://wiki.debian.org/InstallingDebianOn/Thecus/N2800.
  boot.extraModprobeConfig = ''
    options it87 fix_pwm_polarity=1
  '';

  # MUST ship with the modprobe option above — never one without the other.
  #
  # Taking PWM control away from the BIOS means the chip's PWM registers decide
  # the fan speed, and on load they hold a low value (measured 2026-09-13:
  # 3497 -> 962 -> 601 RPM within 5s). Writing pwm*=255 recovered it to
  # ~3900 RPM within two seconds.
  #
  # Deliberately a dumb static maximum rather than a fan curve: a userspace
  # control loop that dies, hangs or gets OOM-killed leaves the fan at whatever
  # it last wrote, which on this chip trends towards stopped.
  systemd.services.it87-fan-safe = {
    description = "Set IT8728F fans to a safe duty cycle (see comment in nnas-hardware.nix)";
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

  # EXPERIMENT (2026-09-13): Atom D2701 is 2-core/4-thread in-order where
  # cpu0+cpu1 are HT siblings and CPU0 carries a thermal-interrupt storm.
  # nosmt drops the HT siblings so one thread cannot starve the other of
  # timer/RCU execution.
  boot.kernelParams = [ "nosmt" ];

  boot.blacklistedKernelModules = [
    "gma500_gfx"
  ];
}
