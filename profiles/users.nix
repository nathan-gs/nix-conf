{ config, lib, pkgs, ... }:

{
  users.users = {
    nathan = {
      isNormalUser = true;
      uid = 2000;
      extraGroups = [ "wheel" "docker" "media" "networkmanager" "surface-control" "dialout" ];
      openssh.authorizedKeys.keys = [
        config.secrets.ssh.ndell.pub
        config.secrets.ssh.nathan-2021.pub
      ];
    };

    femke = {
      uid = 2001;
      extraGroups = [ "media" ];
      isNormalUser = true;
    };

    jo = {
      uid = 2002;
      isNormalUser = true;
    };

    mediaonly = {
      uid = 2003;
      group = "mediaonly";
      home = "/media/media";
      createHome = false;
      extraGroups = [ "users" ];
      isSystemUser = true;
    };

    nills = {
      isNormalUser = true;
      uid = 2004;
      openssh.authorizedKeys.keys = [
        config.secrets.ssh.nills.pub.k0
        config.secrets.ssh.nills.pub.k1
        config.secrets.ssh.nills.pub.k2
        config.secrets.ssh.nills.pub.k3
        config.secrets.ssh.nills.pub.k4
      ];
    };

    wesley = {
      isNormalUser = true;
      uid = 2005;
      openssh.authorizedKeys.keys = [
        config.secrets.ssh.wesley.pub.k0
      ];
      extraGroups = [ "media" ];
    };
  };

  users.groups = {
    mediaonly.gid = 2000;
    media.gid = 2001;
  };

  security.sudo.wheelNeedsPassword = false;

  # Warning true is only valid when setting a hashedPassword.
  users.mutableUsers = true;
}
