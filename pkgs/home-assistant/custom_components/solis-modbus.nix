{ stdenv, pkgs, fetchFromGitHub, buildHomeAssistantComponent }:

buildHomeAssistantComponent rec {

  owner = "Pho3niX90";
  domain = "solis_modbus";
  version = "4.6.0";

  src = fetchFromGitHub {
    owner = owner;
    repo = "solis_modbus";
    rev = "v${version}";
    sha256 = "sha256-NQXKNTG4HHbIqQnJAwcxoqopHIcI4lTyw8qTS25NNcg=";
  };

  propagatedBuildInputs = [
    pkgs.python314Packages.pymodbus
    # 4.6.0 adds modbus-connection[tmodbus]
    pkgs.python314Packages.modbus-connection
    pkgs.python314Packages.tmodbus
  ];

}
