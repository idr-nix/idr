{
  mkDerivation,
  lib,
  aeson,
  base,
  bytestring,
  crypton-connection,
  crypton-x509,
  crypton-x509-store,
  crypton-x509-validation,
  data-default,
  directory,
  http-client,
  http-client-tls,
  http-types,
  idr-common,
  iproute,
  text,
  time,
  tls,
}:
mkDerivation {
  pname = "idr-kubernetes";
  version = "0.1.0.0";
  src = lib.fileset.toSource {
    root = ./.;
    fileset = lib.fileset.unions [./idr-kubernetes.cabal ./src];
  };
  libraryHaskellDepends = [aeson base bytestring crypton-connection crypton-x509 crypton-x509-store crypton-x509-validation data-default directory http-client http-client-tls http-types idr-common iproute text time tls];
  doHaddock = false;
  enableLibraryProfiling = false;
  description = "Kubernetes API client for idr's Haskell controllers";
  license = lib.licenses.mit;
  platforms = lib.platforms.linux;
}
