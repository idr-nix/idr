{
  lib,
  mkDerivation,
  acl,
  aeson,
  async,
  base,
  base64-bytestring,
  crypton,
  crypton-x509,
  bytestring,
  clock,
  containers,
  directory,
  filepath,
  process,
  random,
  text,
  unix,
}:
mkDerivation {
  pname = "idr-common";
  version = "0.1.0.0";
  src = lib.fileset.toSource {
    root = ./.;
    fileset = lib.fileset.unions [./src ./idr-common.cabal];
  };
  libraryHaskellDepends = [aeson async base base64-bytestring bytestring clock containers crypton crypton-x509 directory filepath process random text unix];
  librarySystemDepends = [acl];
  doHaddock = false;
  enableLibraryProfiling = false;
  description = "Code that idr's Haskell programs share";
  license = lib.licenses.mit;
}
