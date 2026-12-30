{pkgs}: let
  generic = import (pkgs.path + "/pkgs/by-name/fo/forgejo/generic.nix");
  forgejo =
    (pkgs.callPackage (generic {
      version = "17.0.3";
      hash = "sha256-G5mom6auVdi5iBV0AWiPHJBUhqa3fmGMBrtkTMU7fz0=";
      npmDepsHash = "sha256-DpKuQ+jVijX0BdldFjkS+8nseJ5DXR4xw+PHGBwHKLQ=";
      vendorHash = "sha256-HRjGncX8oOLqF4+fohgfDx8NPjtW9YzBFsL0JbEfG/E=";
    }) {}).overrideAttrs (old: {
      # Give Go the entire package list once. A separate go test per directory
      # scans and links the same dependency graph hundreds of times.
      checkPhase = pkgs.lib.replaceStrings ["$(getGoDirs test)"] [''"$(getGoDirs test)"''] old.checkPhase;
      patches = old.patches ++ [./credentials.patch ./login-sources.patch ./manage-email.patch ./read-primary.patch];
    });
in
  forgejo
  // {
    # nix-update's reverse-patch probe creates only out, but Forgejo also
    # has a data output. Keep the real derivation for all hash updates.
    forUpdate = forgejo // {patches = [];};
  }
