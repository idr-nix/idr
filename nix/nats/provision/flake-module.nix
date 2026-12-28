{lib, ...}: {
  perSystem = {pkgs, ...}: {
    idr.packages.idr-nats-provision = {
      package = pkgs.callPackage ./. {};
      update = pkgs.writers.writeNu "update-idr-nats-provision" ''
        cd nix/nats/provision
        let spec = (^${lib.getExe' pkgs.cabal2nix "cabal2nix"} .)
        $spec | ^${lib.getExe pkgs.alejandra} --quiet | save --force package.nix
      '';
    };
  };
}
