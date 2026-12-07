{
  lib,
  callPackage,
}: let
  haskellPackages = callPackage ../../haskell/package-set.nix {};
in
  haskellPackages.mkDerivation {
    pname = "idr-oidc-login";
    version = "0.1.0.0";
    src = lib.fileset.toSource {
      root = ./.;
      fileset = lib.fileset.unions [./app ./idr-oidc-login.cabal];
    };
    isExecutable = true;
    isLibrary = false;
    doHaddock = false;
    enableSharedExecutables = false;
    enableSharedLibraries = false;
    enableLibraryProfiling = false;
    executableHaskellDepends = with haskellPackages; [aeson async base base64-bytestring bytestring crypton directory filepath http-client http-client-tls http-types network optparse-applicative process ram text time unix];
    description = "Logs a developer in at an OpenID Connect issuer through a browser";
    license = lib.licenses.mit;
    platforms = lib.platforms.unix;
    mainProgram = "idr-oidc-login";
  }
