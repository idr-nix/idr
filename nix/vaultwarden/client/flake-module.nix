{lib, ...}: {
  perSystem = {pkgs, ...}: {
    idr.packages.idr-vaultwarden = {
      package = pkgs.callPackage ./. {};
      update = pkgs.writers.writeNu "update-idr-vaultwarden" ''
        cd nix/vaultwarden/client
        let spec = (^${lib.getExe' pkgs.cabal2nix "cabal2nix"} .)
        $spec | ^${lib.getExe pkgs.alejandra} --quiet | save --force package.nix
      '';
    };
  };
}
