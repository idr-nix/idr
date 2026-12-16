{
  mkDerivation,
  aeson,
  base,
  base64-bytestring,
  bytestring,
  containers,
  crypton,
  directory,
  filelock,
  filepath,
  http-client,
  http-types,
  idr-agda-setup,
  idr-common,
  idr-kubernetes,
  lib,
  text,
  time,
  unix,
}:
mkDerivation {
  pname = "idr-kubernetes-state";
  version = "0.1.0.0";
  src = ./.;
  isLibrary = false;
  isExecutable = true;
  setupHaskellDepends = [base idr-agda-setup];
  executableHaskellDepends = [
    aeson
    base
    base64-bytestring
    bytestring
    containers
    crypton
    directory
    filelock
    filepath
    http-client
    http-types
    idr-common
    idr-kubernetes
    text
    time
    unix
  ];
  description = "Reconcile authorized Kubernetes resources from NixOS";
  license = lib.meta.getLicenseFromSpdxId "MIT";
  mainProgram = "idr-kubernetes-state";
}
