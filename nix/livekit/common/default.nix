{
  lib,
  mkDerivation,
  aeson,
  base,
  base64-bytestring,
  bytestring,
  crypton,
  ram,
  text,
  time,
}:
mkDerivation {
  pname = "idr-livekit-common";
  version = "0.1.0.0";
  src = lib.fileset.toSource {
    root = ./.;
    fileset = lib.fileset.unions [./src ./idr-livekit-common.cabal];
  };
  libraryHaskellDepends = [aeson base base64-bytestring bytestring crypton ram text time];
  doHaddock = false;
  enableLibraryProfiling = false;
  description = "Short-lived API credentials for IDR's LiveKit services";
  license = lib.licenses.mit;
  platforms = lib.platforms.linux;
}
