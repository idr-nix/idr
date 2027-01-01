# The machine's part of the workers' Ceph CSI drivers.
top: {
  config,
  lib,
  ...
}: let
  workers = top.idr-lib.concatMapServices (name: service:
    lib.optional (service.idr ? kubernetes-ceph-csi.installed) {
      inherit name;
      inherit (service.idr.kubernetes-ceph-csi) installed;
      slice = service.idr.slice.name;
      isolated = (service.idr.kubernetes-node.isolation or "host") == "userNamespace";
    })
  config.system.services;
  modulesOf = worker: lib.mapAttrsToList (_: driver: driver.kernelModule) worker.installed;
in {
  key = toString ./nixos-module.nix;
  imports = [(lib.modules.importApply ./raw-block/module.nix top)];
  # Slice device settings are drain inputs. A second driver of a kind must not
  # repeat the grants and trigger a spurious drain.
  systemd.slices = lib.mkMerge (map (worker: {
      ${worker.slice} = {
        after = ["systemd-modules-load.service"];
        sliceConfig = {
          DevicePolicy = "closed";
          DeviceAllow = ["/dev/kmsg r" "char-pts rw"] ++ lib.optional (!worker.isolated && lib.elem "rbd" (modulesOf worker)) "block-rbd rw";
        };
      };
    })
    workers);
  environment.etc = lib.listToAttrs (lib.concatMap (worker:
    lib.mapAttrsToList (namespace: driver: lib.nameValuePair "idr-ceph-csi/${worker.name}/${namespace}" {source = driver.check;}) worker.installed)
  workers);
  boot.kernelModules = lib.concatMap modulesOf workers;
}
