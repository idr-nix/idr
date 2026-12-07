top: args @ {
  lib,
  config,
  self,
  inputs,
  flake-parts-lib,
  ...
}: let
  inherit (lib) mkOption types;
in {
  imports = [
    top.inputs.flake-parts.flakeModules.modules
  ];

  options.flake = flake-parts-lib.mkSubmoduleOptions {
    idr = mkOption {
      type = types.lazyAttrsOf types.raw;
      default = {};
      description = "Project data read by IDR's modules and scripts, and by projects that use this one as an input.";
    };
  };

  config.flake.nixosModules = config.flake.modules.nixos;
  config.flake.modules = {
    nixos = {};
    flake = {};
    devshell.idr = lib.modules.importApply ./devshell.nix top;
    homeManager = {};
    darwin = {};
    service = {};
    generic = {};
    nixosTest = {};
  };
}
