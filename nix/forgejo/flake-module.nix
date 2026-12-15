top: {lib, ...}: {
  flake.modules.service.forgejo = lib.modules.importApply ./service-module.nix top;
  perSystem = {pkgs, ...}: {
    idr.packages.idr-forgejo = {
      package = pkgs.callPackage ./programs {};
      update = pkgs.writers.writeNu "update-idr-forgejo" ''
        cd nix/forgejo/programs
        let spec = (^${lib.getExe' pkgs.cabal2nix "cabal2nix"} .)
        $spec | ^${lib.getExe pkgs.alejandra} --quiet | save --force package.nix
      '';
    };
    idr.packages.forgejo = {
      package = import ./package.nix {inherit pkgs;};
      update = pkgs.writers.writeNu "update-forgejo" ''
        exec ${lib.getExe pkgs.nix-update} --flake forgejo.forUpdate --override-filename nix/forgejo/package.nix --version-regex 'v(17\.[0-9.]+)'
      '';
    };
  };
  idr.reminders.forgejo = {
    description = ''
      When nixpkgs has Forgejo 17.0.3 or later replace the generic package invocation with pkgs.forgejo.
      Drop the checkPhase override when buildGoModule runs go test on all packages together.
      When nix-update checks patches on multi-output packages, remove forUpdate and target forgejo directly.
      When admin auth accepts credential files for OAuth and LDAP, use those flags and remove credentials.patch, the override and its updater.
    '';
    lastReviewedAt = 1797206400;
    reviewIntervalSec = 30 * 24 * 60 * 60;
  };
}
