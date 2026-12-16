top: {lib, ...}: {
  flake.modules.service.kubevirt-worker = lib.modules.importApply ./service-module.nix top;
  flake.modules.nixos.kubevirt = lib.modules.importApply ./nixos-module.nix top;
  perSystem = {pkgs, ...}: {
    idr.packages.kubevirt-images = {
      package = pkgs.callPackage ./package.nix {};
      update = pkgs.writers.writeNu "update-kubevirt" (builtins.readFile ./update.nu);
    };
  };
}
