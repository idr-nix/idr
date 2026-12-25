{
  mkDerivation,
  aeson,
  async,
  base,
  base64-bytestring,
  binary,
  bytestring,
  clock,
  containers,
  crypton,
  directory,
  hinotify,
  idr-agda-setup,
  idr-common,
  idr-netlink,
  iproute,
  lib,
  network,
  ram,
  random,
  stm,
  systemd,
  text,
  unix,
}:
mkDerivation {
  pname = "idr-etcd-admission";
  version = "0.1.0.0";
  src = ./.;
  isLibrary = false;
  isExecutable = true;
  setupHaskellDepends = [base idr-agda-setup];
  executableHaskellDepends = [
    aeson
    async
    base
    base64-bytestring
    binary
    bytestring
    clock
    containers
    crypton
    directory
    hinotify
    idr-common
    idr-netlink
    iproute
    network
    ram
    random
    stm
    systemd
    text
    unix
  ];
  description = "Admit clients of a host etcd member over WireGuard";
  license = lib.meta.getLicenseFromSpdxId "MIT";
  mainProgram = "idr-etcd-admission";
}
