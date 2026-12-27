top: {lib, ...}: {
  imports = top.idr-lib.importApplyAll top [./checks/yugabytedb.nix ./checks/lifecycle.nix];

  flake.modules.service.yugabytedb = lib.modules.importApply ./service-module.nix top;

  idr.reminders.yugabytedb-master-dns = {
    description = ''
      Check whether yb-tserver can start with an unresolvable member of
      tserver_master_addrs. Once it can, replace idr.mesh.dnsFallback with
      shared = ["yb-masters"] in nix/yugabytedb/service-module.nix.
      In yugabytedb-lifecycle, expect the missing name to be unresolved
      and verify startup and leader changes.
    '';
    lastReviewedAt = 1798243200; # 2026-12-26 UTC
    reviewIntervalSec = 90 * 24 * 60 * 60;
  };

  idr.reminders.yugabytedb-refresh-rules = {
    description = ''
      Check whether yb-ts-cli refresh_flags makes YSQL reload changed
      ysql_hba_conf_csv and ysql_ident_conf_csv. Once it does, remove
      set_flag and its flag from `main reload` in nix/yugabytedb/node.nu.
      Verify with yugabytedb-lifecycle, then remove this reminder.
    '';
    lastReviewedAt = 1798243200; # 2026-12-26 UTC
    reviewIntervalSec = 90 * 24 * 60 * 60;
  };

  idr.reminders.yugabytedb-uninformed-leader = {
    description = ''
      Check whether are_nodes_safe_to_take_down refuses while the leading
      master still lacks the tablet report of a server it is asked about.
      Once it does, remove `informed-leader` and the second request from
      nix/yugabytedb/node.nu. Verify with yugabytedb-lifecycle, which asks
      right after the leading master stopped, then remove this reminder.
    '';
    lastReviewedAt = 1798329600; # 2026-12-27 UTC
    reviewIntervalSec = 90 * 24 * 60 * 60;
  };

  perSystem = {pkgs, ...}: let
    package = pkgs.callPackage ./package.nix {};
    series = lib.versions.majorMinor package.version;
  in {
    packages = lib.optionalAttrs (lib.meta.availableOn pkgs.stdenv.hostPlatform package) {
      yugabytedb = package;
      idr-yugabytedb = pkgs.callPackage ./admin.nix {};
    };

    idr.packages.${package.pname} = {
      inherit package;
      # The release archives' names carry a build number, which the Git
      # tags do not: the release notes link the archives.
      update = pkgs.writers.writeNu "update-${package.pname}" ''
        let page = http get "https://docs.yugabyte.com/stable/releases/ybdb-releases/v${series}/"
        let found = $page | parse --regex 'https://software[.]yugabyte[.]com/releases/(?<release>${lib.replaceStrings ["."] ["[.]"] series}[.][0-9]+[.][0-9]+)/yugabyte-(?<version>[0-9.]+-b[0-9]+)-linux-x86_64[.]tar[.]gz'
        if ($found | is-empty) {
          error make --unspanned {msg: "Found no YugabyteDB ${series} release archive."}
        }
        exec ${lib.getExe pkgs.nix-update} --flake ${package.pname} --version ($found | first | get version) --custom-dep src-x86_64-linux --custom-dep src-aarch64-linux
      '';
    };
  };
}
