{lib, ...}: {
  perSystem = {pkgs, ...}: {
    idr.packages.idr-sonarqube-provision = {
      package = pkgs.callPackage ./. {};
      update = pkgs.writers.writeNu "update-idr-sonarqube-provision" ''
        cd nix/sonarqube/provision
        let spec = (^${lib.getExe' pkgs.cabal2nix "cabal2nix"} .)
        $spec | ^${lib.getExe pkgs.alejandra} --quiet | save --force package.nix
      '';
    };
  };
}
