{
  mkDerivation,
  aeson,
  async,
  base,
  bytestring,
  containers,
  directory,
  filepath,
  hinotify,
  idr-agda-setup,
  idr-common,
  lib,
  network,
  process,
  stm,
  systemd,
  text,
  unix,
}:
mkDerivation {
  pname = "idr-cilium-broker";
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
    containers
    directory
    filepath
    hinotify
    idr-common
    network
    process
    stm
    systemd
    text
    unix
  ];
  description = "Run Cilium's CNI plugin on the host for an isolated worker";
  license = lib.meta.getLicenseFromSpdxId "MIT";
}
