top: {lib, ...}: {
  imports = top.idr-lib.importApplyAll top [./checks/service.nix];

  flake.modules.service.weaviate = lib.modules.importApply ./service-module.nix top;

  perSystem = {pkgs, ...}: {
    idr.packages.idr-weaviate-provision = {
      package = pkgs.callPackage ./provision {};
      update = pkgs.writers.writeNu "update-idr-weaviate-provision" ''
        cd nix/weaviate/provision
        let spec = (^${lib.getExe' pkgs.cabal2nix "cabal2nix"} .)
        $spec | ^${lib.getExe pkgs.alejandra} --quiet | save --force package.nix
      '';
    };
  };
}
