{
  mkDerivation,
  aeson,
  base,
  bytestring,
  directory,
  filepath,
  idr-agda-setup,
  idr-common,
  lib,
  network,
  text,
  unix,
}:
mkDerivation {
  pname = "idr-raw-block";
  version = "0.1.0.0";
  src = ./.;
  isLibrary = false;
  isExecutable = true;
  setupHaskellDepends = [base idr-agda-setup];
  executableHaskellDepends = [
    aeson
    base
    bytestring
    directory
    filepath
    idr-common
    network
    text
    unix
  ];
  description = "Hold raw RBD volumes open for kubelet without sharing loop devices";
  license = lib.meta.getLicenseFromSpdxId "MIT";
  mainProgram = "idr-raw-block";
}
