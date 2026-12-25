top: {lib, ...}: {
  imports = top.idr-lib.importApplyAll top [./checks/evaluation.nix ./checks/standalone.nix ./checks/cluster.nix ./checks/members.nix];

  flake.modules.service.rustfs = lib.modules.importApply ./service-module.nix top;

  perSystem = {
    pkgs,
    system,
    ...
  }:
    lib.optionalAttrs (builtins.elem system ["x86_64-linux" "aarch64-linux"]) {
      idr.packages.rustfs = {
        package = pkgs.callPackage ./package.nix {};
        update = pkgs.writers.writeNu "update-rustfs" ''
          ^${lib.getExe pkgs.nix-update} --flake rustfs --override-filename nix/rustfs/package.nix
          ^${lib.getExe pkgs.nix-update} --flake rustfs.console --override-filename nix/rustfs/package.nix
        '';
      };
      packages = {
        idr-rustfs = pkgs.callPackage ./programs {};
        idr-rustfs-cli = pkgs.callPackage ./admin.nix {};
      };
    };

  idr.reminders.rustfs-package = {
    description = ''
      Check whether the pinned nixpkgs has RustFS 1.1.0 or later. Once it
      has, make the package of nix/rustfs nixpkgs' rustfs, remove
      nix/rustfs/package.nix and idr.packages.rustfs, and run the rustfs-*
      checks.
    '';
    lastReviewedAt = 1798070400; # 2026-12-24 UTC
    reviewIntervalSec = 30 * 24 * 60 * 60;
  };

  idr.reminders.rustfs-rebalance = {
    description = ''
      Check whether a RustFS release contains the rebalance fixes of
      https://github.com/rustfs/rustfs/pull/10757 and
      https://github.com/rustfs/rustfs/pull/10839. Update the package with
      `idr-update-packages rustfs`, make idr.rustfs.cluster.rebalance default
      to true in nix/rustfs/service-module.nix, take the fault out of its
      description, say so in nix/rustfs/README.md, adjust the default that
      nix/rustfs/checks/evaluation.nix expects and run rustfs-members.
    '';
    lastReviewedAt = 1798070400; # 2026-12-24 UTC
    reviewIntervalSec = 30 * 24 * 60 * 60;
  };

  idr.reminders.rustfs-remove-user = {
    description = ''
      Check whether RustFS remove-user checks storage when its IAM cache
      misses a user. Once absence is authoritative, drop the set-user-status
      fallback in Access.hs and accept a missing user on removal. Until then
      verify the missing-user response on upgrades with rustfs-standalone.
    '';
    lastReviewedAt = 1798156800; # 2026-12-25 UTC
    reviewIntervalSec = 90 * 24 * 60 * 60;
  };

  idr.reminders.rustfs-rpc-secret = {
    description = ''
      Check whether a RustFS release accepts a second internode RPC secret,
      as its main branch does with a secret file. Then give
      idr.rustfs.cluster.rpcSecret a rotation that keeps the cluster serving:
      the previous value through `previousOf`, restarts by turns, and the
      guide's steps in nix/rustfs/README.md.
    '';
    lastReviewedAt = 1798070400; # 2026-12-24 UTC
    reviewIntervalSec = 90 * 24 * 60 * 60;
  };

  idr.reminders.rustfs-hot-reload = {
    description = ''
      On each RustFS minor release, compare rustfs/src/pool_reload.rs and the
      /rustfs/admin/v3/pools routes with what
      nix/rustfs/programs/src/IDR/RustFS/Expansion.hs sends and expects:
      the requests and answers of maintenance/status, maintenance/enter,
      preflight and maintenance/exit, the configuration file that a reload
      rewrites, and the start of a member that joins. Compare also what
      nix/rustfs/service-module.nix copies from RustFS: the paths that the
      gateways refuse with rustfs/src/server/prefix.rs, and `builtin` with
      DEFAULT_POLICIES in crates/policy/src/policy/policy.rs. Run
      rustfs-members.
    '';
    lastReviewedAt = 1798070400; # 2026-12-24 UTC
    reviewIntervalSec = 90 * 24 * 60 * 60;
  };
}
