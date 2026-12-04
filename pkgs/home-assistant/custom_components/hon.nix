{ lib, stdenv, pkgs, fetchFromGitHub, buildHomeAssistantComponent }:

buildHomeAssistantComponent rec {
  owner = "gvigroux";
  domain = "hon";
  version = "0.8.7";

  src = fetchFromGitHub {
    owner = "gvigroux";
    repo = "hon";
    rev = version;
    sha256 = "sha256-QyD1Kt1i49xq9s4EvTsiptvfsUaOp/7iduMEz2Vb7+c=";
  };


  meta = with lib; {
    description = "Home Assistant component supporting hOn cloud.";
    homepage = "https://github.com/gvigroux/hon";
    license = licenses.asl20;
    maintainers = with maintainers; [ nathan-gs ];
  };
  
}
