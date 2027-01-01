top: {lib, ...}: {
  imports = top.idr-lib.importApplyAll top [./checks/web.nix];

  flake.modules.service.element-web = lib.modules.importApply ./service-module.nix top;

  perSystem = {pkgs, ...}: {
    idr.packages.element-web = {
      package = pkgs.callPackage ./package.nix {};
      # Element Web's modules are released from the same repository.
      update = pkgs.writers.writeNu "update-element-web" ''
        exec ${lib.getExe pkgs.nix-update} --flake element-web --version-regex '^v([0-9.]+)$'
      '';
    };
  };

  idr.reminders.element-web-package = {
    description = ''
      Check whether the NixOS release that nixpkgs follows receives Element
      Web's releases soon after upstream, security fixes above all. Once it
      does, default idr.element-web.package to nixpkgs' element-web-unwrapped,
      remove nix/element-web/package.nix and idr.packages.element-web, and
      run the element-web checks. Its config.json names matrix.org, so check
      that the module still replaces it.
    '';
    lastReviewedAt = 1798329600; # 2026-12-27 UTC
    reviewIntervalSec = 90 * 24 * 60 * 60;
  };
}
