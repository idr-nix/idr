{
  mkDerivation,
  aeson,
  async,
  base,
  bytestring,
  containers,
  filepath,
  http-client,
  http-client-tls,
  http-types,
  idr-common,
  lib,
  postgresql-simple,
  text,
  time,
}:
mkDerivation {
  pname = "idr-ntfy-relay";
  version = "0.1.0.0";
  src = ./.;
  isLibrary = false;
  isExecutable = true;
  executableHaskellDepends = [
    aeson
    async
    base
    bytestring
    containers
    filepath
    http-client
    http-client-tls
    http-types
    idr-common
    postgresql-simple
    text
    time
  ];
  description = "Forward ntfy messages to chat services";
  license = lib.meta.getLicenseFromSpdxId "MIT";
  mainProgram = "idr-ntfy-relay";
}
