top: {lib, ...}: {
  flake.modules = {
    nixos.time = lib.modules.importApply ./nixos-module.nix top;
    service.time = lib.modules.importApply ./service-module.nix top;
  };

  perSystem = {
    pkgs,
    system,
    ...
  }:
    lib.optionalAttrs (builtins.elem system ["x86_64-linux" "aarch64-linux"]) {
      idr.packages.idr-time-sources = {
        package = pkgs.callPackage ./sources {};
        update = pkgs.writers.writeNu "update-idr-time-sources" ''
          cd nix/time/sources
          let spec = (^${lib.getExe' pkgs.cabal2nix "cabal2nix"} .)
          $spec | ^${lib.getExe pkgs.alejandra} --quiet | save --force package.nix
        '';
      };
    };
}
