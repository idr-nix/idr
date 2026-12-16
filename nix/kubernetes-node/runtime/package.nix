{
  mkDerivation,
  aeson,
  aeson-pretty,
  base,
  bytestring,
  containers,
  crypton,
  directory,
  filelock,
  filepath,
  idr-agda-setup,
  idr-common,
  lib,
  network,
  process,
  random,
  text,
  time,
  unix,
}:
mkDerivation {
  pname = "idr-kubernetes-worker";
  version = "0.1.0.0";
  src = ./.;
  isLibrary = false;
  isExecutable = true;
  setupHaskellDepends = [base idr-agda-setup];
  executableHaskellDepends = [
    aeson
    aeson-pretty
    base
    bytestring
    containers
    crypton
    directory
    filelock
    filepath
    idr-common
    network
    process
    random
    text
    time
    unix
  ];
  description = "ID reservations and namespaces of Kubernetes workers";
  license = lib.meta.getLicenseFromSpdxId "MIT";
  mainProgram = "idr-kubernetes-worker";
}
