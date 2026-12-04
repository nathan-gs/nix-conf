{ stdenv, pkgs, fetchFromGitHub, buildHomeAssistantComponent }:

buildHomeAssistantComponent rec {

  owner = "Pho3niX90";
  domain = "solis_modbus";
  # Pinned to our fork: upstream v4.6.0 + a fix for pymodbus 3.16.
  # 4.6.0's custom rtu_framer.py calls DecodePDU.lookupPduClass() and
  # PDU.calculateRtuFrameSize(), both gone in pymodbus 3.16 (nixpkgs ships
  # 3.16.2). Every reply raised AttributeError in
  # SerialTransport.intern_read_ready and the link read as "no response"
  # (seen live 2026-12-04). Upstream PR: Pho3niX90/solis_modbus#590.
  # Go back to an upstream tag once a release contains it.
  version = "4.6.0-unstable-2026-12-04";

  src = fetchFromGitHub {
    owner = "nathan-gs";
    repo = "solis_modbus";
    rev = "23fdc30180fb456a433c38d19ffdbb839aee1b27"; # fix/pymodbus-3.16-rtu-framer
    hash = "sha256-PHrEDItUZzNN9JDFNOrC3sdgeiuEszOb2P4ksFQbnF8=";
  };

  propagatedBuildInputs = [
    pkgs.python314Packages.pymodbus
    # 4.6.0 adds modbus-connection[tmodbus]
    pkgs.python314Packages.modbus-connection
    pkgs.python314Packages.tmodbus
  ];

}
