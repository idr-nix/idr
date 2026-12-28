{
  mkDerivation,
  aeson,
  base,
  bytestring,
  containers,
  filepath,
  http-client,
  http-types,
  idr-common,
  iproute,
  lib,
  text,
  time,
}:
mkDerivation {
  pname = "idr-pdns-provision";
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
    http-client
    http-types
    idr-common
    iproute
    text
    time
  ];
  description = "Reconcile PowerDNS zones and record sets";
  license = lib.meta.getLicenseFromSpdxId "MIT";
  mainProgram = "idr-pdns-provision";
}
