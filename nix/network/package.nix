{
  mkDerivation,
  aeson,
  async,
  base,
  binary,
  bytestring,
  containers,
  crypton,
  directory,
  filepath,
  hinotify,
  idr-agda-setup,
  idr-common,
  idr-netlink,
  iproute,
  lib,
  network,
  network-uri,
  stm,
  systemd,
  text,
  time,
  unix,
  unliftio,
}:
mkDerivation {
  pname = "idr-network";
  version = "0.1.0.0";
  src = ./.;
  isLibrary = false;
  isExecutable = true;
  setupHaskellDepends = [base idr-agda-setup];
  executableHaskellDepends = [
    aeson
    async
    base
    binary
    bytestring
    containers
    crypton
    directory
    filepath
    hinotify
    idr-common
    idr-netlink
    iproute
    network
    network-uri
    stm
    systemd
    text
    time
    unix
    unliftio
  ];
  description = "Reconcile IDR network namespaces and their links";
  license = lib.meta.getLicenseFromSpdxId "MIT";
  mainProgram = "idr-network";
}
