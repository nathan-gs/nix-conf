{ stdenv, pkgs, fetchFromGitHub, buildHomeAssistantComponent }:

buildHomeAssistantComponent rec {

  owner = "bramstroker";
  domain = "powercalc";
  version = "1.27.1";

  src = fetchFromGitHub {
    owner = owner;
    repo = "homeassistant-powercalc";
    rev = "refs/tags/v${version}";
    hash = "sha256-IuAZ4EdoKYaUcNlLvkGN09e7LvGrXJTKD7tO1hZT0CI=";
  };
  
  propagatedBuildInputs = [
    pkgs.python314Packages.numpy
  ];

}
