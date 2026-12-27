top: {lib, ...}: {
  imports = top.idr-lib.importApplyAll top [./checks/cluster.nix ./checks/operations.nix ./checks/gateways.nix ./checks/tenants.nix ./checks/recovery.nix ./checks/declarations.nix ./checks/disks.nix ./checks/realm.nix ./checks/clients.nix ./checks/managers.nix ./checks/data.nix ./checks/dashboard.nix ./checks/mirror.nix ./checks/multisite.nix ./checks/single.nix];

  flake.modules.service = {
    ceph = lib.modules.importApply ./service-module.nix top;
    ceph-rgw = lib.modules.importApply ./rgw.nix top;
    ceph-nfs = lib.modules.importApply ./nfs.nix top;
  };

  # A client's runtime directories are named `idr-ceph-<service>-<client>`,
  # and the owner of a mapped image is found by them.
  flake.modules.nixos.ceph = {config, ...}: {
    assertions = [
      {
        assertion = lib.allUnique (top.idr-lib.concatMapServices (unit: service: lib.concatMap (name: ["${unit}-${name}" "${unit}-${name}-host"]) (lib.attrNames (service.idr.ceph-client or {}))) config.system.services);
        message = "Two Ceph clients of the machine's services would share a runtime directory, as those of the service `a-b` with the client `c` and of `a` with `b-c`: rename one.";
      }
    ];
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
      ceph = pkgs.callPackage ./package.nix {};
      idr-ceph = pkgs.callPackage ./programs {};
      idr-ceph-admin = pkgs.callPackage ./admin.nix {};
    };

    checks = lib.optionalAttrs available {
      ceph-evaluation = assert import ./checks/evaluation.nix {inherit top lib system;};
        pkgs.runCommand "ceph-evaluation" {} "touch $out";
    };
  };

  idr.reminders.ceph-mgr-notify-types = {
    description = ''
      Check whether the base class MgrModule in nixpkgs' Ceph defines
      NOTIFY_TYPES, or whether the manager no longer records a module without
      it as crashed.

      Once it does, remove nix/ceph/mgr-modules.nix and the default of
      mgr_module_path in nix/ceph/service-module.nix, and run the
      ceph-managers check, which finds no module crashes.
    '';
    lastReviewedAt = 1797984000; # 2026-12-23 UTC
    reviewIntervalSec = 60 * 24 * 60 * 60;
  };

  idr.reminders.ceph-initial-read-lease = {
    description = ''
      Check whether nixpkgs' Ceph sets the length of read leases when an OSD
      creates a placement group: PeeringState's constructor assigns
      `readable_interval` (https://tracker.ceph.com/issues/81851, merged into
      main as https://github.com/ceph/ceph/pull/72799).

      Once it does, remove nix/ceph/ceph-initial-read-lease.patch with
      nix/ceph/package.nix, make `idr.ceph.package` default to `pkgs.ceph`,
      which is not compiled here then, and run the ceph-single check, which
      moves placement groups between OSDs.
    '';
    lastReviewedAt = 1797897600; # 2026-12-22 UTC
    reviewIntervalSec = 60 * 24 * 60 * 60;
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
