top: {lib, ...}: {
  flake.modules.service.forgejo-runner-cache = lib.modules.importApply ./service-module.nix top;
}
