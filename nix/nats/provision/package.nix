{
  mkDerivation,
  aeson,
  base,
  bytestring,
  containers,
  filepath,
  idr-common,
  lib,
  libnats,
  text,
  time,
  vector,
}:
mkDerivation {
  pname = "idr-nats-provision";
  version = "0.1.0.0";
  src = ./.;
  isLibrary = false;
  isExecutable = true;
  executableHaskellDepends = [
    aeson
    base
    bytestring
    containers
    filepath
    idr-common
    text
    time
    vector
  ];
  executablePkgconfigDepends = [libnats];
  description = "Reconcile NATS JetStream streams and consumers";
  license = lib.meta.getLicenseFromSpdxId "MIT";
  mainProgram = "idr-nats-provision";
}
