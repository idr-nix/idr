{
  mkDerivation,
  async,
  base,
  bytestring,
  containers,
  idr-agda-setup,
  iproute,
  lib,
  stm,
  text,
  unix,
}:
mkDerivation {
  pname = "idr-datagram";
  version = "0.1.0.0";
  src = ./.;
  setupHaskellDepends = [base idr-agda-setup];
  libraryHaskellDepends = [
    async
    base
    bytestring
    containers
    iproute
    stm
    text
    unix
  ];
  description = "Exchange UDP datagrams with the kernel through a TUN device";
  license = lib.meta.getLicenseFromSpdxId "MIT";
}
