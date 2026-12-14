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
  process,
  text,
  unix,
}:
mkDerivation {
  pname = "idr-pci";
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
    process
    text
    unix
  ];
  description = "Manage PCI assignments for system services";
  license = lib.meta.getLicenseFromSpdxId "MIT";
  mainProgram = "idr-pci";
}
