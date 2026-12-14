{
  mkDerivation,
  aeson,
  base,
  bytestring,
  containers,
  directory,
  filelock,
  filepath,
  idr-agda-setup,
  idr-common,
  lib,
  network,
  process,
  text,
  unix,
}:
mkDerivation {
  pname = "idr-shared-mounts";
  version = "0.1.0.0";
  src = ./.;
  isLibrary = false;
  isExecutable = true;
  setupHaskellDepends = [base idr-agda-setup];
  executableHaskellDepends = [
    aeson
    base
    bytestring
    containers
    directory
    filelock
    filepath
    idr-common
    network
    process
    text
    unix
  ];
  description = "Share mount trees between system services";
  license = lib.meta.getLicenseFromSpdxId "MIT";
  mainProgram = "idr-shared-mounts";
}
