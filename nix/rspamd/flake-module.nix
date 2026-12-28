top: {lib, ...}: {
  flake.modules.service.rspamd = lib.modules.importApply ./service-module.nix top;
}
