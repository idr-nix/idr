top: {lib, ...}: {
  imports = top.idr-lib.importApplyAll top [./checks/cluster.nix ./checks/operations.nix ./checks/gateways.nix ./checks/tenants.nix ./checks/recovery.nix ./checks/declarations.nix ./checks/disks.nix ./checks/realm.nix ./checks/clients.nix ./checks/managers.nix ./checks/data.nix ./checks/dashboard.nix ./checks/mirror.nix ./checks/multisite.nix ./checks/single.nix];

  flake.modules.service = {
    ceph = lib.modules.importApply ./service-module.nix top;
    ceph-rgw = lib.modules.importApply ./rgw.nix top;
    ceph-nfs = lib.modules.importApply ./nfs.nix top;
  };

  perSystem = {
    pkgs,
    system,
    ...
  }: let
    # Follows nixpkgs' Ceph, which builds on Linux only.
    available = lib.meta.availableOn pkgs.stdenv.hostPlatform pkgs.ceph;
  in {
    packages = lib.optionalAttrs available {
      idr-ceph = pkgs.callPackage ./programs {};
      idr-ceph-admin = pkgs.callPackage ./admin.nix {};
    };

    checks = lib.optionalAttrs available {
      ceph-evaluation = assert import ./checks/evaluation.nix {inherit top lib system;};
        pkgs.runCommand "ceph-evaluation" {} "touch $out";
    };
  };

  idr.reminders.ceph-release = {
    description = ''
      Review the Ceph module after the next NixOS release.

      Once nixpkgs follows that release, check its ceph: when it is a new
      major release, read its release notes for what the module relies on:
      the commands and JSON of nix/ceph/programs (auth, config, osd pool, fs,
      mgr module, mon, rbd, radosgw-admin), the BlueStore label's `osd_uuid`
      and `ready`, and the kernel that its client needs for the cluster's keys
      (nix/ceph/README.md, Clients). Run the ceph-* checks.
    '';
    lastReviewedAt = 1795910400; # 2026-11-29 UTC
    reviewIntervalSec = 182 * 24 * 60 * 60;
  };
}
