{
  mkDerivation,
  aeson,
  async,
  base,
  bytestring,
  clock,
  containers,
  crypton,
  directory,
  dns,
  filepath,
  idr-agda-setup,
  idr-common,
  idr-netlink,
  iproute,
  lib,
  network,
  ram,
  stm,
  text,
  time,
  unix,
}:
mkDerivation {
  pname = "idr-connectivity-lan";
  version = "0.1.0.0";
  src = ./.;
  isLibrary = false;
  isExecutable = true;
  setupHaskellDepends = [base idr-agda-setup];
  executableHaskellDepends = [
    aeson
    async
    base
    bytestring
    clock
    containers
    crypton
    directory
    dns
    filepath
    idr-common
    idr-netlink
    iproute
    network
    ram
    stm
    text
    time
    unix
  ];
  description = "Find trusted machines on the local network";
  license = lib.meta.getLicenseFromSpdxId "MIT";
  mainProgram = "idr-connectivity-lan";
}
