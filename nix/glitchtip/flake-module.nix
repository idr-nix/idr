top: {lib, ...}: {
  imports = top.idr-lib.importModules ./checks top;

  flake.modules.service.glitchtip = lib.modules.importApply ./service-module.nix top;
  idr.reminders.glitchtip-login = {
    description = "Check for upstream OIDC auto-redirect and passwordless login settings. When available use them and remove oidc.nix and the glitchtip-oidc package.";
    lastReviewedAt = 1797285043;
    reviewIntervalSec = 90 * 24 * 60 * 60;
  };
  # Not in idr.packages: its version follows nixpkgs' glitchtip.
  perSystem = {pkgs, ...}: {
    packages.glitchtip-oidc = import ./oidc.nix pkgs.glitchtip;
  };
}
