{
  mkDerivation,
  aeson,
  base,
  bytestring,
  containers,
  directory,
  http-client,
  http-types,
  idr-agda-setup,
  lib,
  process,
  text,
  time,
}:
mkDerivation {
  pname = "idr-forgejo";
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
    http-client
    http-types
    process
    text
    time
  ];
  description = "Applies Forgejo declarations";
  license = lib.meta.getLicenseFromSpdxId "MIT";
  mainProgram = "idr-forgejo";
}
