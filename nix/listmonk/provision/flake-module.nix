{lib, ...}: {
  perSystem = {pkgs, ...}: {
    idr.packages.idr-listmonk-provision = {
      package = pkgs.callPackage ./. {};
      update = pkgs.writers.writeNu "update-idr-listmonk-provision" ''
        cd nix/listmonk/provision
        let spec = (^${lib.getExe' pkgs.cabal2nix "cabal2nix"} .)
        $spec | ^${lib.getExe pkgs.alejandra} --quiet | save --force package.nix
      '';
    };
  };
}
