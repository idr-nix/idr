{
  mkDerivation,
  aeson,
  async,
  base,
  bytestring,
  clock,
  idr-common,
  iproute,
  lib,
  plum,
  unix,
}:
mkDerivation {
  pname = "idr-portmap";
  version = "0.1.0.0";
  src = ./.;
  isLibrary = false;
  isExecutable = true;
  executableHaskellDepends = [
    aeson
    async
    base
    bytestring
    clock
    idr-common
    iproute
    unix
  ];
  executableSystemDepends = [plum];
  description = "Keep one UDP port mapped on the local gateway";
  license = lib.meta.getLicenseFromSpdxId "MIT";
  mainProgram = "idr-portmap";
}
