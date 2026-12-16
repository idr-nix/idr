{
  lib,
  callPackage,
  buildPackages,
  util-linux,
  runCommandCC,
  pkg-config,
  libseccomp,
}: let
  haskellPackages = callPackage ../../haskell/package-set.nix {};
  # Only the native filter is needed on the worker.
  filter =
    runCommandCC "worker-runtime.bpf" {
      nativeBuildInputs = [pkg-config];
      buildInputs = [libseccomp];
    } ''
      $CC -Wall -Wextra -Werror ${./cbits/runtime-filter.c} -o compile-filter $(pkg-config --cflags --libs libseccomp)
      ./compile-filter > "$out"
    '';
in
  haskellPackages.callPackage ./package.nix {
    mkDerivation = attrs:
      haskellPackages.mkDerivation (attrs
        // {
          doHaddock = false;
          enableSharedExecutables = false;
          enableSharedLibraries = false;
          enableLibraryProfiling = false;
          executableToolDepends = [(lib.getBin buildPackages.haskellPackages.Agda)];
          postPatch = ''
            substituteInPlace src/IDR/Worker/Linux.hs \
              --replace-fail '@setpriv@' '${lib.getExe' util-linux "setpriv"}' \
              --replace-fail '@filter@' '${filter}'
          '';
          platforms = lib.platforms.linux;
        });
  }
