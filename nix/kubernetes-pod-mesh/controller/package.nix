{
  mkDerivation,
  aeson,
  async,
  base,
  bytestring,
  containers,
  crypton,
  directory,
  filepath,
  hinotify,
  idr-agda-setup,
  idr-common,
  idr-kubernetes,
  lib,
  stm,
  text,
  time,
}:
mkDerivation {
  pname = "idr-kubernetes-pod-mesh";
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
    crypton
    directory
    filepath
    hinotify
    idr-common
    idr-kubernetes
    stm
    text
    time
  ];
  description = "Approve and maintain the mesh bindings of Kubernetes Pods";
  license = lib.meta.getLicenseFromSpdxId "MIT";
  mainProgram = "idr-kubernetes-pod-mesh";
}
