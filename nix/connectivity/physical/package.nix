{
  mkDerivation,
  aeson,
  async,
  base,
  bytestring,
  containers,
  idr-common,
  iproute,
  lib,
  network,
  network-uri,
  stm,
  systemd,
  text,
  unix,
}:
mkDerivation {
  pname = "idr-underlay";
  version = "0.1.0.0";
  src = ./.;
  isLibrary = true;
  isExecutable = true;
  libraryHaskellDepends = [
    aeson
    async
    base
    bytestring
    containers
    idr-common
    iproute
    network
    network-uri
    stm
    systemd
    text
  ];
  executableHaskellDepends = [
    async
    base
    bytestring
    idr-common
    network
    stm
    text
    unix
  ];
  description = "Observes a host's physical network";
  license = lib.meta.getLicenseFromSpdxId "MIT";
  mainProgram = "idr-underlay";
}
