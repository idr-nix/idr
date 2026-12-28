{lib, ...}: {
  perSystem = {pkgs, ...}: {
    idr.packages.idr-goalert-provision = {
      package = pkgs.callPackage ./. {};
      update = pkgs.writers.writeNu "update-idr-goalert-provision" ''
        cd nix/goalert/provision
        let spec = (^${lib.getExe' pkgs.cabal2nix "cabal2nix"} .)
        $spec | ^${lib.getExe pkgs.alejandra} --quiet | save --force package.nix
      '';
    };
  };
}
