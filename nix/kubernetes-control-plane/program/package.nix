{
  mkDerivation,
  aeson,
  base,
  bytestring,
  containers,
  crypton,
  filepath,
  idr-agda-setup,
  idr-common,
  lib,
  process,
  text,
  time,
  unix,
}:
mkDerivation {
  pname = "idr-kubernetes-control-plane";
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
    crypton
    filepath
    idr-common
    process
    text
    time
    unix
  ];
  description = "Guard and follow what the API servers of a cluster agree on";
  license = lib.meta.getLicenseFromSpdxId "MIT";
  mainProgram = "idr-kubernetes-control-plane";
}
