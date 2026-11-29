{
  lib,
  mkDerivation,
  base,
  Cabal,
  filepath,
}:
mkDerivation {
  pname = "idr-agda-setup";
  version = "0.1.0.0";
  src = lib.fileset.toSource {
    root = ./.;
    fileset = lib.fileset.unions [./src ./idr-agda-setup.cabal];
  };
  libraryHaskellDepends = [base Cabal filepath];
  doHaddock = false;
  enableLibraryProfiling = false;
  description = "Cabal setup hooks that compile a package's Agda kernels to Haskell";
  license = lib.licenses.mit;
}
