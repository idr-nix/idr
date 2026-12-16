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
  dns,
  filepath,
  grapesy,
  idr-agda-setup,
  idr-common,
  idr-kubernetes,
  idr-netlink,
  idr-worker-api,
  iproute,
  lib,
  network,
  proto-lens,
  random,
  stm,
  systemd,
  text,
  time,
  unix,
}:
mkDerivation {
  pname = "idr-pod-mesh";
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
    dns
    filepath
    grapesy
    idr-common
    idr-kubernetes
    idr-netlink
    idr-worker-api
    iproute
    network
    proto-lens
    random
    stm
    systemd
    text
    time
    unix
  ];
  description = "Attach Kubernetes Pods of one worker to the IDR mesh";
  license = lib.meta.getLicenseFromSpdxId "MIT";
  mainProgram = "idr-pod-mesh";
}
