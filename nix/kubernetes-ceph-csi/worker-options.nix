{lib, ...}: let
  inherit (lib) mkOption types;
in {
  _class = "service";
  options.idr.kubernetes-ceph-csi.installed = mkOption {
    type = types.attrsOf (types.submodule {
      options = {
        kernelModule = mkOption {
          type = types.str;
          description = "Kernel client of the driver.";
        };
        check = mkOption {
          type = types.package;
          description = "Host command that tells whether the kernel still uses a CephX client.";
        };
      };
    });
    default = {};
    internal = true;
    description = "Ceph CSI drivers on this worker, by namespace, for the machine.";
  };
}
