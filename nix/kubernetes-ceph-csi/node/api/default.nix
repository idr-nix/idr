{
  lib,
  mkDerivation,
  base,
  Cabal,
  protobuf,
  proto-lens-protoc,
  proto-lens-runtime,
  proto-lens-setup,
}:
mkDerivation {
  pname = "idr-csi-api";
  version = "0.1.0.0";
  src = lib.fileset.toSource {
    root = ./.;
    fileset = lib.fileset.unions [./proto ./src ./Setup.hs ./idr-csi-api.cabal];
  };
  setupHaskellDepends = [base Cabal proto-lens-setup];
  libraryHaskellDepends = [base proto-lens-runtime];
  libraryToolDepends = [protobuf proto-lens-protoc];
  doHaddock = false;
  enableLibraryProfiling = false;
  description = "CSI node and kubelet registration messages";
  license = lib.licenses.mit;
}
