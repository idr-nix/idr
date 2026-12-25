top: {lib, ...}: {
  flake.modules.service.etcd-proxy = lib.modules.importApply ./service.nix top;
}
