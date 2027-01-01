# What the drivers' module makes of a declaration, without the bootstrap
# service, whose work the checks do themselves.
{
  top,
  lib,
  pkgs,
}: drivers:
(lib.evalModules {
  class = "service";
  specialArgs.systemdPackage = pkgs.systemd;
  modules = [
    top.self.modules.service.kubernetes-ceph-csi
    {
      options.idr = {
        kubernetes-bootstrap.infrastructure = lib.mkOption {type = lib.types.listOf lib.types.raw;};
        secrets-used = lib.mkOption {type = lib.types.listOf lib.types.raw;};
      };
      config.idr.kubernetes-ceph-csi = {inherit drivers;};
    }
  ];
}).config.idr
