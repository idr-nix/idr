{lib, ...}: {
  perSystem = {pkgs, ...}: {
    idr.packages.idr-pdns-provision = {
      package = pkgs.callPackage ./. {};
      update = pkgs.writers.writeNu "update-idr-pdns-provision" ''
        cd nix/pdns/provision
        let spec = (^${lib.getExe' pkgs.cabal2nix "cabal2nix"} .)
        $spec | ^${lib.getExe pkgs.alejandra} --quiet | save --force package.nix
      '';
    };
  };
}
