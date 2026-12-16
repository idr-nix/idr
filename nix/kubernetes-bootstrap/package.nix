{
  mkDerivation,
  aeson,
  base,
  bytestring,
  containers,
  crypton,
  directory,
  filepath,
  hinotify,
  http-client,
  idr-agda-setup,
  idr-common,
  idr-kubernetes,
  lib,
  text,
  time,
  unix,
}:
mkDerivation {
  pname = "idr-kubernetes-bootstrap";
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
    directory
    filepath
    hinotify
    http-client
    idr-common
    idr-kubernetes
    text
    time
    unix
  ];
  description = "Bootstrap Kubernetes access from a mesh service";
  license = lib.meta.getLicenseFromSpdxId "MIT";
  mainProgram = "idr-kubernetes-bootstrap";
}
