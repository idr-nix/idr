top: {lib, ...}: {
  imports = top.idr-lib.importModules ./checks top;
  flake.modules.nixos.pci = lib.modules.importApply ./nixos-module.nix top;

  idr.reminders.pci-state-without-deferred = {
    description = ''
      idr-pci still reads a state file that an earlier release wrote
      without `deferred`, and then restarts the consumers of absent devices
      once. The file is in /run. Once every machine with `idr.pci` has
      rebooted or was deployed after 2026-12-27, make `deferred` in
      nix/pci/program/src/Types.hs required and remove `ungrouped` from
      Main.hs.
    '';
    lastReviewedAt = 1798329600; # 2026-12-27 UTC
    reviewIntervalSec = 91 * 24 * 60 * 60;
  };
  perSystem = {
    pkgs,
    system,
    ...
  }:
    lib.optionalAttrs (builtins.elem system ["x86_64-linux" "aarch64-linux"]) {
      idr.packages.idr-pci = {
        package = pkgs.callPackage ./program {};
        update = pkgs.writers.writeNu "update-idr-pci" ''
          cd nix/pci/program
          let spec = (^${lib.getExe' pkgs.cabal2nix "cabal2nix"} .)
          $spec | ^${lib.getExe pkgs.alejandra} --quiet | save --force package.nix
        '';
      };
    };
}
