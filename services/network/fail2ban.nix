{ config, pkgs, lib, ... }:
{
  services.fail2ban = {
    enable = true;
    bantime-increment.enable = true;

    # Same ranges nginx treats as internal (home-network.nix): LAN, the
    # WireGuard subnet and localhost. Sourced from there rather than repeated
    # so the two can never drift -- previously only the LAN was listed, which
    # left a WireGuard client bannable by any jail even though nginx already
    # trusts it.
    ignoreIP = config.homeNetwork.trustedSources;
  };

  # Restrict fail2ban's systemd journal reader to local journals only
  # (SD_JOURNAL_LOCAL_ONLY = 1). Without this, python-systemd opens
  # /var/log/journal/remote/ too and feeds nnas's forwarded logs into
  # nhtpc's jails.
  systemd.services.fail2ban.serviceConfig.Environment = [
    "F2B_SYSTEMD_DEFAULT_FLAGS=1"
  ];
}
