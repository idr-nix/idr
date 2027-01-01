top: {lib, ...}: {
  imports = top.idr-lib.importApplyAll top [./checks/service.nix];

  flake.modules.service.dex = lib.modules.importApply ./service-module.nix top;

  # Not in idr.packages: its version follows nixpkgs' dex-oidc.
  perSystem = {pkgs, ...}: {
    packages.dex-refresh = pkgs.callPackage ./package.nix {};
  };

  idr.reminders.dex-refresh = {
    description = ''
      Check whether nixpkgs' dex-oidc is newer than 2.46.1 and contains
      https://github.com/dexidp/dex/pull/4991. Then make it the default of
      idr.dex.package again, and remove the dex-refresh package and
      nix/dex/package.nix.
    '';
    lastReviewedAt = 1798502400; # 2026-12-29 UTC
    reviewIntervalSec = 30 * 24 * 60 * 60;
  };
}
