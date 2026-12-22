{
  mkDerivation,
  aeson,
  base,
  base64-bytestring,
  bytestring,
  containers,
  directory,
  filepath,
  idr-agda-setup,
  idr-common,
  lib,
  text,
  time,
  unix,
}:
mkDerivation {
  pname = "idr-secret-history";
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
    directory
    filepath
    idr-common
    text
    time
    unix
  ];
  description = "Retain one previous value during a secret rotation";
  license = lib.meta.getLicenseFromSpdxId "MIT";
  mainProgram = "idr-secret-history";
}
