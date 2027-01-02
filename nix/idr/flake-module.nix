top: args @ {
  inputs,
  lib,
  config,
  flake-parts-lib,
  ...
}: let
  cfg = config.idr;
in
  # A project whose flake.nix takes this module from the inputs of its outputs
  # imports the production module in its lab flavour too.
  if (args.idr-lab or false) && !top.idr-lib.lab.enable
  then {imports = [top.self.idr.lab.modules.flake.idr];}
  else {
    imports = lib.attrValues (top.idr-lib.importFlakeModules ./. top);

    options.idr = {
      projectName = lib.mkOption {
        description = ''
          Project name
        '';
        type = lib.types.str;
      };
    };

    options.perSystem = flake-parts-lib.mkPerSystemOption ({
      config,
      system,
      pkgs,
      ...
    }: {
      formatter = lib.mkDefault pkgs.alejandra;
    });
  }
