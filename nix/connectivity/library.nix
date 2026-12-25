# Keep the checks out of the library source and compile Agda modules in
# packages that use the project's custom Setup.hs.
source: {
  lib,
  buildPackages,
  callPackage,
  mkDerivation,
}:
callPackage (source + "/package.nix") {
  mkDerivation = attrs: let
    agda = lib.pathIsRegularFile (source + "/Setup.hs");
  in
    mkDerivation (attrs
      // {
        src = lib.fileset.toSource {
          root = source;
          fileset = lib.fileset.unions ([
              (source + "/src")
              (source + "/${attrs.pname}.cabal")
            ]
            ++ lib.optional agda (source + "/Setup.hs") ++ lib.optional (attrs.isExecutable or false) (source + "/app"));
        };
        libraryToolDepends = lib.optional agda (lib.getBin buildPackages.haskellPackages.Agda);
        doHaddock = false;
        enableLibraryProfiling = false;
        platforms = lib.platforms.linux;
      });
}
