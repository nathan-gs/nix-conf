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
    rev = "e54e63024a89ce727ae30282a4123fda42baacdb";
    hash = "sha256-e9f29aIH2IwpJu+Czh35lDHs9AzyMzH65PSiGxZz2wE=";
  };

  # manifest declares no requirements, but the code imports `requests`
  # (which is also a Home Assistant core dependency).
  dependencies = [ python3Packages.requests ];

}
