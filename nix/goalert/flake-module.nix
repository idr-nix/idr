top: {lib, ...}: {
  imports = [./provision/flake-module.nix] ++ top.idr-lib.importApplyAll top [./checks/service.nix];
  flake.modules.service.goalert = lib.modules.importApply ./service-module.nix top;

  perSystem = {pkgs, ...}: let
    package = pkgs.callPackage ./package.nix {};
    sources = lib.concatMapStringsSep " " (system: "--custom-dep src-${system}") package.meta.platforms;
  in {
    idr.packages.goalert = {
      inherit package;
      update = pkgs.writers.writeNu "update-goalert" ''
        exec ${lib.getExe pkgs.nix-update} --flake goalert --version-regex '^v([0-9.]+)$' --no-src ${sources}
      '';
    };
  };

  idr.reminders.goalert-package = {
    description = ''
      Check whether nixpkgs provides GoAlert with its embedded web UI.
      If it does, use that package in nix/goalert/service-module.nix, remove
      nix/goalert/package.nix and its idr.packages entry, and run the
      GoAlert checks.
    '';
    lastReviewedAt = 1798416000; # 2026-12-28 UTC
    reviewIntervalSec = 180 * 24 * 60 * 60;
  };
}
