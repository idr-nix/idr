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
  vector,
}:
mkDerivation {
  pname = "idr-weaviate-provision";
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
    vector
  ];
  description = "Reconcile Weaviate collections and access";
  license = lib.meta.getLicenseFromSpdxId "MIT";
  mainProgram = "idr-weaviate-provision";
}
