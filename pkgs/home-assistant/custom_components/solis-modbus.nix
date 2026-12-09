{ stdenv, pkgs, fetchFromGitHub, buildHomeAssistantComponent }:

buildHomeAssistantComponent rec {

  owner = "Pho3niX90";
  domain = "solis_modbus";
  version = "4.7.0-rc.3";

  src = fetchFromGitHub {
    owner = owner;
    repo = "solis_modbus";
    rev = "v${version}";
    hash = "sha256-yELU7nUp3c6S8dh0kbM8H2ZG7/jqiRhpZ7JUMJ9qMng=";
  };

  propagatedBuildInputs = [
    pkgs.python314Packages.pymodbus
    # 4.6.0 adds modbus-connection[tmodbus]
    pkgs.python314Packages.modbus-connection
    pkgs.python314Packages.tmodbus
  ];

}
