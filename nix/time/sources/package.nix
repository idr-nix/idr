{
  mkDerivation,
  aeson,
  base,
  bytestring,
  containers,
  directory,
  filepath,
  hinotify,
  idr-agda-setup,
  idr-common,
  iproute,
  lib,
  text,
  unix,
}:
mkDerivation {
  pname = "idr-time-sources";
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
    directory
    filepath
    hinotify
    idr-common
    iproute
    text
    unix
  ];
  description = "Follow mesh and uplink NTP sources";
  license = lib.meta.getLicenseFromSpdxId "MIT";
  mainProgram = "idr-time-sources";
}
