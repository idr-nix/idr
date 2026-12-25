{
  mkDerivation,
  aeson,
  async,
  base,
  bytestring,
  containers,
  crypton-x509-store,
  crypton-x509-system,
  idr-common,
  lib,
  network,
  random,
  stm,
  text,
  tls,
}:
mkDerivation {
  pname = "idr-rendezvous";
  version = "0.1.0.0";
  src = ./.;
  libraryHaskellDepends = [
    aeson
    async
    base
    bytestring
    containers
    crypton-x509-store
    crypton-x509-system
    idr-common
    network
    random
    stm
    text
    tls
  ];
  description = "Exchanges small messages between machines through a NATS server";
  license = lib.meta.getLicenseFromSpdxId "MIT";
}
