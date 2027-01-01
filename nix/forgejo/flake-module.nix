top: {lib, ...}: {
  imports = top.idr-lib.importModules ./checks top;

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
      When admin auth accepts credential files for OAuth and LDAP, use those flags and remove credentials.patch.
      When update-oauth applies skip-local-2fa and an update that clears a source's SSH key attribute revokes the keys it brought in, remove login-sources.patch.
      When Forgejo can prevent external accounts from changing email addresses in the web UI, activation and REST API, switch to that setting and remove manage-email.patch.
      When Forgejo can direct API reads including lookups during writes to the primary, switch the provisioner to that feature and remove read-primary.patch and its request header.
      Remove the package override and its updater once no patches or overrides remain.
    '';
    lastReviewedAt = 1797206400;
    reviewIntervalSec = 30 * 24 * 60 * 60;
  };
}
