top: {
  config,
  lib,
  ...
}: let
  common = import ../../../ceph/checks/common.nix {inherit top lib;};
  declaration = common.gatewayCluster {
    idr.ceph = {
      mons = ["a" "b"];
      cluster.pools.rbd = {
        application.rbd = {};
        properties = common.smallPool;
      };
      cluster.rbd.rbd.namespaces.guests = {};
      clients.app = {
        meshId = "a1a1a1a1a1a1";
        psk = common.key "client-psk";
        key = common.key "client-app";
        caps = {
          mon = "profile rbd";
          osd = "profile rbd pool=rbd namespace=guests, allow rw pool=rbd object_prefix rbd_info";
        };
      };
    };
  };
in {
  imports = [(lib.modules.importApply ../../../mesh/checks/fixture.nix {inherit top;})];
  nodes =
    lib.genAttrs ["alpha" "beta"] (name: {
      imports = [(common.machine name)];
      virtualisation.cores = lib.mkForce 4;
      virtualisation.emptyDiskImages = lib.mkForce [8192];
      system.services.ceph = common.service declaration (removeAttrs common.daemons.${name} ["mds"]);
    })
    // {
      host = {pkgs, ...}: {
        boot.kernelPackages = pkgs.linuxPackages_latest;
        environment.systemPackages = [pkgs.ceph];
        idr.mesh = {
          publicAddresses = ["192.168.1.3"];
          etcd.main = {
            username = "mesh-gamma";
            password = common.key "mesh-gamma";
          };
        };
        idr.microvm.vms.worker = {
          cephClient = config.nodes.alpha.system.services.ceph.idr.ceph.clients.app;
          disks.system.rbd = "rbd/guests/system";
        };
      };
    };
}
