{ pkgs, fetchFromGitHub, buildHomeAssistantComponent, python3Packages }:

buildHomeAssistantComponent rec {

  owner = "nathan-gs";
  domain = "technicolor_cga";
  version = "0.9.6b1-throughput";

  # Pinned to our fork's wan-throughput branch (on top of upstream 0.9.6b1),
  # which exposes the 64-bit WAN traffic totals (ThrptDnload/ThrptUpload) from
  # overview/devStat so totals don't clamp at 2**32-1 (~4.3 GB). Submitted
  # upstream as woody6402/techniclor_cga#4 — repoint back to woody6402 once
  # merged.
  src = fetchFromGitHub {
    owner = "nathan-gs";
    repo = "techniclor_cga";              # note: upstream repo name is misspelled
    rev = "3b7ca8d4d7a3941401113d8894ac27f6bfcca55e";
    hash = "sha256-5iAFz8z1UN4hcSTXZlNJAip8LvwLE/Gp9xfV26+XLp4=";
  };

  # manifest declares no requirements, but the code imports `requests`
  # (which is also a Home Assistant core dependency).
  dependencies = [ python3Packages.requests ];

}
