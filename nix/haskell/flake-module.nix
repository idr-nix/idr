top: {lib, ...}: {
  idr.reminders.haskell-shell-cabal = {
    description = ''
      Check whether GHC ships Cabal 3.15 or later, as
      `ghc-pkg list Cabal` in the development shell shows.

      If so, remove Cabal_3_16_1_0 from nix/haskell/flake-module.nix and
      allow-newer from nix/cabal.project, and let
      nix/haskell/idr-agda-setup/idr-agda-setup.cabal accept that version.
    '';
    lastReviewedAt = 1797379200; # 2026-12-16 UTC
    reviewIntervalSec = 182 * 24 * 60 * 60;
  };

  idr.reminders.haskell-x509-names = {
    description = ''
      Check whether nixpkgs has crypton-x509-validation 1.10.2 or later in
      haskellPackages. From that version on, it compares an address only with
      the IP alternative names, and takes the common name only without
      alternative names.

      If so, remove `named` and hookValidateName from `certified` in
      nix/haskell/idr-kubernetes/src/IDR/Kubernetes/Client.hs, with the
      imports that only they use. Keep checkLeafKeyPurpose, and `literal`,
      which also decides about SNI.
    '';
    lastReviewedAt = 1798156800; # 2026-12-25 UTC
    reviewIntervalSec = 90 * 24 * 60 * 60;
  };

  perSystem = {
    config,
    pkgs,
    system,
    ...
  }:
    lib.optionalAttrs (builtins.elem system ["x86_64-linux" "aarch64-linux"]) {
      # One GHC and HLS for every Haskell package in nix/cabal.project. cabal
      # builds the local packages from source; their dependencies come from
      # the package set.
      devshells.default = let
        haskellPackages = pkgs.callPackage ./package-set.nix {};
        directories = map (lib.removePrefix "  ") (lib.filter (lib.hasPrefix "  ") (lib.splitString "\n" (builtins.readFile ../cabal.project)));
        # A package has the name of its .cabal file.
        nameIn = directory: lib.removeSuffix ".cabal" (lib.findFirst (lib.hasSuffix ".cabal") (throw "nix/${directory} has no .cabal file") (builtins.attrNames (builtins.readDir (../. + "/${directory}"))));
        names = map nameIn directories;
        local = map (name: haskellPackages.${name} or config.packages.${name}) names;
        dependencies = kind: lib.concatMap (package: package.getCabalDeps.${kind} or []) local;
        external =
          lib.filter (package: package != null && !(builtins.elem (package.pname or "") names))
          (dependencies "setupHaskellDepends" ++ dependencies "libraryHaskellDepends" ++ dependencies "executableHaskellDepends");
      in {
        packages = [
          # cabal repl needs a later Cabal for custom setups than GHC ships.
          (haskellPackages.ghcWithPackages (_: lib.unique external ++ [haskellPackages.Cabal_3_16_1_0]))
          pkgs.haskellPackages.haskell-language-server
          # HLS loads the packages with cabal, whose custom setups run agda.
          pkgs.cabal-install
          pkgs.pkg-config
          (lib.getBin pkgs.haskellPackages.Agda)
        ];
        env = [
          {
            name = "PKG_CONFIG_PATH";
            prefix = lib.makeSearchPathOutput "dev" "lib/pkgconfig" (lib.unique (dependencies "libraryPkgconfigDepends" ++ dependencies "executablePkgconfigDepends"));
          }
          {
            name = "LIBRARY_PATH";
            prefix = lib.makeLibraryPath (lib.unique (dependencies "librarySystemDepends" ++ dependencies "executableSystemDepends"));
          }
        ];
      };
    };
}
