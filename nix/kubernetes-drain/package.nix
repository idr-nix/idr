{
  mkDerivation,
  aeson,
  async,
  base,
  base64-bytestring,
  bytestring,
  containers,
  crypton,
  crypton-x509-store,
  data-default,
  dbus,
  directory,
  filelock,
  filepath,
  http-types,
  idr-agda-setup,
  idr-common,
  idr-kubernetes,
  lib,
  network,
  process,
  stm,
  text,
  time,
  tls,
  unix,
}:
mkDerivation {
  pname = "idr-kubernetes-drain";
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
    crypton-x509-store
    data-default
    dbus
    directory
    filelock
    filepath
    http-types
    idr-common
    idr-kubernetes
    network
    process
    stm
    text
    time
    tls
    unix
  ];
  description = "Serialize Kubernetes worker maintenance";
  license = lib.meta.getLicenseFromSpdxId "MIT";
  mainProgram = "idr-kubernetes-drain";
}
