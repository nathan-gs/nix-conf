{ stdenv, pkgs, fetchFromGitHub, buildHomeAssistantComponent }:

buildHomeAssistantComponent rec {

  owner = "Pho3niX90";
  domain = "solis_modbus";
  # Held at 4.2.5: 4.6.0's custom rtu_framer.py (the "modbus hardening" in
  # 4.6.0) calls DecodePDU.lookupPduClass() and PDU.calculateRtuFrameSize(),
  # both gone in pymodbus 3.16 (now _lookupPduClass / decoder.calculateRtuFrameSize
  # → x_calculateRtuFrameSize). Every reply raised AttributeError in
  # SerialTransport.intern_read_ready, so the link read as "no response".
  # Seen live 2026-12-04. 4.2.5 runs fine on pymodbus 3.16.2. Re-bump once
  # upstream's framer supports 3.16 — before HA 2026.12, which drops the
  # update-listener reload 4.2.5 still uses.
  version = "4.2.5";

  src = fetchFromGitHub {
    owner = owner;
    repo = "solis_modbus";
    rev = "v${version}";
    sha256 = "sha256-hzkw+KXp+Ck5bTpMX3YzZe7etMzoxoLHo13jX/1NWEI=";
  };

  propagatedBuildInputs = [
    pkgs.python314Packages.pymodbus
  ];

}
