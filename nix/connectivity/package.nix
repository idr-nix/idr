{
  mkDerivation,
  aeson,
  async,
  base,
  base16-bytestring,
  bencoding,
  binary,
  bytestring,
  clock,
  containers,
  crc32c,
  crypton,
  directory,
  filepath,
  hinotify,
  http-client,
  http-types,
  idr-agda-setup,
  idr-common,
  idr-datagram,
  idr-netlink,
  idr-rendezvous,
  idr-turn,
  idr-underlay,
  iproute,
  lib,
  network,
  network-uri,
  ram,
  random,
  stm,
  text,
  time,
  unix,
  unliftio,
}:
mkDerivation {
  pname = "idr-connectivity";
  version = "0.1.0.0";
  src = ./.;
  isLibrary = false;
  isExecutable = true;
  setupHaskellDepends = [base idr-agda-setup];
  executableHaskellDepends = [
    aeson
    async
    base
    base16-bytestring
    bencoding
    binary
    bytestring
    clock
    containers
    crc32c
    crypton
    directory
    filepath
    hinotify
    http-client
    http-types
    idr-common
    idr-datagram
    idr-netlink
    idr-rendezvous
    idr-turn
    idr-underlay
    iproute
    network
    network-uri
    ram
    random
    stm
    text
    time
    unix
    unliftio
  ];
  description = "Resolve and maintain machine UDP paths";
  license = lib.meta.getLicenseFromSpdxId "MIT";
  mainProgram = "idr-connectivity";
}
