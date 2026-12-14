top: {lib, ...}: {
  imports = top.idr-lib.importModules ./checks top;

  flake.modules.nixos.systemd = lib.modules.importApply ./nixos-module.nix top;
  flake.modules.service.preset = {
    _class = "service";
    key = toString ./preset.nix;
    idr.preset.enable = lib.mkDefault true;
  };
  perSystem = {
    pkgs,
    system,
    ...
  }:
    lib.optionalAttrs (builtins.elem system ["x86_64-linux" "aarch64-linux"]) {
      idr.packages.idr-shared-mounts = {
        package = pkgs.callPackage ./mounts {};
        update = pkgs.writers.writeNu "update-idr-shared-mounts" ''
          cd nix/systemd/mounts
          let spec = (^${lib.getExe' pkgs.cabal2nix "cabal2nix"} .)
          $spec | ^${lib.getExe pkgs.alejandra} --quiet | save --force package.nix
        '';
      };
    };
}
