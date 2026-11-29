{
  lib,
  mkDerivation,
  aeson,
  base,
  bytestring,
  hedis,
  idr-common,
  process,
  text,
}:
mkDerivation {
  pname = "idr-sip-common";
  version = "0.1.0.0";
  src = lib.fileset.toSource {
    root = ./.;
    fileset = lib.fileset.unions [./src ./idr-sip-common.cabal];
  };
  libraryHaskellDepends = [aeson base bytestring hedis idr-common process text];
  doHaddock = false;
  enableLibraryProfiling = false;
  description = "What the programs of a SIP gateway share";
  license = lib.licenses.mit;
  platforms = lib.platforms.linux;
}
