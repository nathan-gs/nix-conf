{ config, pkgs, lib, ... }:
{

  networking.firewall.allowedTCPPorts = [ 22 ];
  
  # Enable the OpenSSH daemon.
  services.openssh.enable = true;

  services.openssh.settings = {
    PermitRootLogin = "no";
    PasswordAuthentication = false;
    KbdInteractiveAuthentication = false;
    X11Forwarding = false;
    AllowUsers = [ "nathan" "nills" "wesley" "mediaonly" ];
  };
  services.openssh.ports = [ 22 ];

  services.openssh.extraConfig = ''
    Match Group mediaonly
      ChrootDirectory /media/media
      ForceCommand internal-sftp
      AllowTcpForwarding no
      AllowAgentForwarding no
      X11Forwarding no
  '';

  # NixOS already enables the `sshd` jail when openssh + fail2ban are enabled;
  # configure it directly rather than adding a second overlapping jail.
  services.fail2ban.jails.sshd.settings = {
    filter = "sshd[mode=aggressive]";
  };



}
