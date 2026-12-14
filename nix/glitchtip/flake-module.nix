top: {lib, ...}: {
  flake.modules.service.glitchtip = lib.modules.importApply ./service-module.nix top;
  idr.reminders.glitchtip-login = {
    description = "Check for upstream OIDC auto-redirect and passwordless login settings. When available use them and remove oidc.nix and the glitchtip-oidc package.";
    lastReviewedAt = 1797285043;
    reviewIntervalSec = 90 * 24 * 60 * 60;
  };
  perSystem = {pkgs, ...}: {
    idr.packages.glitchtip-oidc = {
      package = import ./oidc.nix pkgs.glitchtip;
      update = pkgs.writers.writeNu "update-glitchtip-oidc" ''
        ^nix flake update nixpkgs
        ^nix build .#glitchtip-oidc
      '';
    };
  };
}
