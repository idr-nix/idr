top: {lib, ...}: {
  imports = top.idr-lib.importApplyAll top [./checks/evaluation.nix ./checks/standalone.nix ./checks/sentinel.nix ./checks/cluster.nix ./checks/automatic.nix];

  flake.modules.service.valkey = lib.modules.importApply ./service-module.nix top;

  perSystem = {
    pkgs,
    system,
    ...
  }:
    lib.optionalAttrs (builtins.elem system ["x86_64-linux" "aarch64-linux"]) {
      idr.packages.valkey = {
        package = pkgs.callPackage ./package.nix {};
        # Stays on the 9.1 series, which the module supports.
        update = pkgs.writeShellScript "update-valkey" ''
          exec ${lib.getExe pkgs.nix-update} --flake valkey \
            --override-filename nix/valkey/package.nix \
            --version-regex '^(9\.1\.[0-9]+)$'
        '';
      };
      packages = {
        idr-valkey = pkgs.callPackage ./programs {};
        idr-valkey-proxy = pkgs.callPackage ./proxy {};
        idr-valkey-cli = pkgs.callPackage ./admin.nix {valkey = top.self.packages.${system}.valkey;};
      };
    };

  idr.reminders.valkey-versions = {
    description = ''
      Check Valkey's 9.1 releases for security and bug fixes, and update
      nix/valkey/package.nix with `idr-update-packages valkey`; run the
      valkey-* checks. Once nixpkgs has 9.1.4 or later, make the package
      nixpkgs' valkey and remove the override. Before moving to another
      series, compare its configuration, ACL and Sentinel commands with what
      the module writes and runs, and its directives that CONFIG SET does
      not take with `atStart` in nix/valkey/settings.nix.
    '';
    lastReviewedAt = 1796428800; # 2026-12-05 UTC
    reviewIntervalSec = 30 * 24 * 60 * 60;
  };
}
