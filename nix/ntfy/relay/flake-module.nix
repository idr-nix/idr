{lib, ...}: {
  perSystem = {pkgs, ...}: {
    idr.packages.idr-ntfy-relay = {
      package = pkgs.callPackage ./. {};
      update = pkgs.writers.writeNu "update-idr-ntfy-relay" ''
        cd nix/ntfy/relay
        let spec = (^${lib.getExe' pkgs.cabal2nix "cabal2nix"} .)
        $spec | ^${lib.getExe pkgs.alejandra} --quiet | save --force package.nix
      '';
    };
  };
}
