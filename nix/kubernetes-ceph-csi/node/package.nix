{
  mkDerivation,
  aeson,
  async,
  base,
  base64-bytestring,
  bytestring,
  containers,
  crypton,
  directory,
  filepath,
  grapesy,
  grpc-spec,
  hinotify,
  idr-agda-setup,
  idr-common,
  idr-csi-api,
  idr-kubernetes,
  lib,
  microlens,
  network,
  process,
  proto-lens,
  stm,
  text,
  time,
  transformers,
  unix,
}:
mkDerivation {
  pname = "idr-csi-node";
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
    bytestring
    containers
    crypton
    directory
    filepath
    grapesy
    grpc-spec
    hinotify
    idr-common
    idr-csi-api
    idr-kubernetes
    microlens
    network
    process
    proto-lens
    stm
    text
    time
    transformers
    unix
  ];
  description = "CSI node service for Kubernetes workers in a user namespace";
  license = lib.meta.getLicenseFromSpdxId "MIT";
  mainProgram = "idr-csi-node";
}
