{ config, pkgs, ... }:

{
  environment.systemPackages = with pkgs; [
    pkgs.nixpkgs-unstable.esphome
    pkgs.nixpkgs-unstable.claude-code
    pkgs.nixpkgs-unstable.grok-build
    antigravity-cli
    github-cli
  ];
}
