{
  lib,
  mkDerivation,
  async,
  base,
  binary,
  bytestring,
  containers,
  iproute,
  network,
  nftables,
  unix,
}:
mkDerivation {
  pname = "idr-netlink";
  version = "0.1.0.0";
  src = lib.fileset.toSource {
    root = ./.;
    fileset = lib.fileset.unions [./cbits ./src ./idr-netlink.cabal];
  };
  libraryHaskellDepends = [async base binary bytestring containers iproute network unix];
  libraryPkgconfigDepends = [nftables];
  doHaddock = false;
  enableLibraryProfiling = false;
  description = "Read Linux network state in the current or a pinned namespace";
  license = lib.licenses.mit;
}
