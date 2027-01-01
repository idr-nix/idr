top: {lib, ...}: {
  imports = top.idr-lib.importApplyAll top [./checks/etcd-proxy-service.nix];

  flake.modules.service.etcd-proxy = lib.modules.importApply ./service.nix top;
}
