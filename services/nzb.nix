{ config, pkgs, lib, ... }:

{

  services.nzbget = {
    enable = false;
    group = "media";
  };
}
