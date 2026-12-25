{
  mkDerivation,
  async,
  base,
  binary,
  bytestring,
  clock,
  containers,
  crypton,
  idr-agda-setup,
  lib,
  network,
  openssl,
  ram,
  stm,
  text,
}:
mkDerivation {
  pname = "idr-turn";
  version = "0.1.0.0";
  src = ./.;
  setupHaskellDepends = [base idr-agda-setup];
  libraryHaskellDepends = [
    async
    base
    binary
    bytestring
    clock
    containers
    crypton
    network
    ram
    stm
    text
  ];
  libraryPkgconfigDepends = [openssl];
  description = "STUN discovery and TURN allocations over UDP, DTLS and TLS";
  license = lib.meta.getLicenseFromSpdxId "MIT";
}
