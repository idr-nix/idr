top: {lib, ...}: {
  flake.modules.service.grafana-image-renderer = lib.modules.importApply ./service-module.nix top;
}
