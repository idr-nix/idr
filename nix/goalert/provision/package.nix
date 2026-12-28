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
  lib,
  text,
  time,
}:
mkDerivation {
  pname = "idr-goalert-provision";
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
    text
    time
  ];
  description = "Reconcile GoAlert services and escalation policies";
  license = lib.meta.getLicenseFromSpdxId "MIT";
  mainProgram = "idr-goalert-provision";
}
