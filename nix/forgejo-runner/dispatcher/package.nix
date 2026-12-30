{
  mkDerivation,
  aeson,
  async,
  base,
  bytestring,
  containers,
  crypton,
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
  ram,
  stm,
  text,
  time,
  unix,
  wai,
  warp,
}:
mkDerivation {
  pname = "idr-forgejo-runner";
  version = "0.1.0.0";
  src = ./.;
  isLibrary = false;
  isExecutable = true;
  setupHaskellDepends = [base idr-agda-setup];
  executableHaskellDepends = [
    aeson
    async
    base
    bytestring
    containers
    crypton
    directory
    filepath
    http-client
    http-client-tls
    http-types
    idr-common
    network
    process
    ram
    stm
    text
    time
    unix
    wai
    warp
  ];
  description = "Dispatch Forgejo Actions attempts to foreground executors";
  license = lib.meta.getLicenseFromSpdxId "MIT";
  mainProgram = "idr-forgejo-runner";
}
