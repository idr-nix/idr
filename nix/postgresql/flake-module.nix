top: {lib, ...}: {
  imports = top.idr-lib.importApplyAll top [./checks/cluster.nix ./checks/backup.nix ./checks/upgrade.nix ./checks/team.nix];

  flake.modules.service.postgresql = lib.modules.importApply ./service-module.nix top;

  perSystem = {pkgs, ...}: {
    packages = lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
      idr-postgresql = pkgs.callPackage ./admin.nix {};
    };
    # The module builds it for the cluster's PostgreSQL.
    idr.packages = let
      validator = pkgs.postgresql_18.pkgs.callPackage ./validator {};
    in {
      pgbackrest = {
        package = pkgs.callPackage ./pgbackrest-package.nix {};
        update = pkgs.writers.writeNu "update-pgbackrest" ''
          ^${lib.getExe pkgs.nix-update} --flake pgbackrest --version-regex 'release/(.*)' --override-filename nix/postgresql/pgbackrest-package.nix
        '';
      };
      pg_oauth_validator.package = validator;
      libjwt-static.package = validator.libjwt;
    };
  };

  idr.reminders.pgbouncer-start-only = {
    description = ''
      Compare `startOnly` in nix/postgresql/client.nix with the settings
      that PgBouncer's source marks CF_NO_RELOAD (src/main.c), for the
      version in nixpkgs. A setting that is missing from the list applies
      by a reload, which PgBouncer ignores for it.
    '';
    lastReviewedAt = 1798329600; # 2026-12-27 UTC
    reviewIntervalSec = 182 * 24 * 60 * 60;
  };

  idr.reminders.pgbackrest = {
    description = ''
      Once nixpkgs packages pgBackRest 2.60.1 or newer, use pkgs.pgbackrest
      for every major in pgbackrest.nix. Remove pgbackrest-package.nix and
      its idr.packages entry and run the postgresql-upgrade check.
    '';
    lastReviewedAt = 1797105391; # 2026-12-12 UTC
    reviewIntervalSec = 91 * 24 * 60 * 60;
  };

  idr.reminders.postgresql-oauth = {
    description = ''
      Check pg_oauth_validator and libpq's OAuth on NixOS.

      - pg_oauth_validator, in nix/postgresql/validator, is a prerelease.
        Once it has a stable release, update it with `idr-update-packages
        pg_oauth_validator libjwt-static` and check the two versions together.
      - nixpkgs' libpq finds libpq-oauth, which has its device flow, only
        through LD_LIBRARY_PATH (https://github.com/NixOS/nixpkgs/issues/504158).
        Once that is fixed, remove LD_LIBRARY_PATH from the PostgreSQL
        guide's team access and from nix/postgresql/checks/team.nix.
    '';
    lastReviewedAt = 1796849952; # 2026-12-09 UTC
    reviewIntervalSec = 91 * 24 * 60 * 60;
  };
}
