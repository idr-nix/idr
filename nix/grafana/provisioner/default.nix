{
  lib,
  callPackage,
}: let
  haskellPackages = callPackage ../../haskell/package-set.nix {};
in
  haskellPackages.mkDerivation {
    pname = "idr-grafana-provision";
    version = "0.1.0.0";
    src = lib.fileset.toSource {
      root = ./.;
      fileset = lib.fileset.unions [./app ./src ./idr-grafana-provision.cabal];
    };
    isExecutable = true;
    isLibrary = false;
    doHaddock = false;
    enableSharedExecutables = false;
    enableSharedLibraries = false;
    enableLibraryProfiling = false;
    executableHaskellDepends = with haskellPackages; [aeson base base64-bytestring bytestring containers crypton directory filepath http-client http-types idr-common process ram scientific systemd text time unix vector];
    description = "Applies a Grafana's declared folders, dashboards and alerting through its API";
    license = lib.licenses.mit;
    platforms = lib.platforms.linux;
    mainProgram = "idr-grafana-provision";
  }
