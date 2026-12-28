{
  mkDerivation,
  aeson,
  base,
  bytestring,
  containers,
  directory,
  filepath,
  http-client,
  http-client-tls,
  http-types,
  idr-agda-setup,
  idr-common,
  lib,
  network,
  process,
  text,
  time,
  unix,
}:
mkDerivation {
  pname = "idr-vaultwarden";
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
    http-client
    http-client-tls
    http-types
    idr-common
    network
    process
    text
    time
    unix
  ];
  description = "Reconcile Vaultwarden organizations and published logins";
  license = lib.meta.getLicenseFromSpdxId "MIT";
  mainProgram = "idr-vaultwarden";
}
