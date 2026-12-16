{ pkgs, fetchFromGitHub, buildHomeAssistantComponent, python3Packages }:

buildHomeAssistantComponent rec {

  owner = "woody6402";
  domain = "technicolor_cga";
  version = "0.9.6b3";

  # Back on upstream: our 64-bit overview/devStat WAN byte counters
  # (woody6402/techniclor_cga#4) are included in 0.9.6b2/0.9.6b3, which also
  # adds compact HTTP DEBUG logging, excludes hostTbl from Recorder, and stops
  # requesting unsupported MACAddressRT/WanAddressMode fields.
  src = fetchFromGitHub {
    owner = "woody6402";
    repo = "techniclor_cga";              # note: upstream repo name is misspelled
    rev = version;
    hash = "sha256-bUTyJRalg5n76n9akFezaS6JOhxSU+3vdqAO8fTrx+o=";
  };

  # manifest declares no requirements, but the code imports `requests`
  # (which is also a Home Assistant core dependency).
  dependencies = [ python3Packages.requests ];

}
