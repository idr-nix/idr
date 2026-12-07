# NixOS options of a Nixpkgs source as nixosOptionsDoc's JSON input, using the
# documentation tooling from another Nixpkgs. Evaluated while building.
{
  nixpkgs,
  tooling,
  system,
}: let
  source = toString nixpkgs;
  options =
    (import (nixpkgs + "/nixos/lib/eval-config.nix") {
      inherit system;
      lib = import (nixpkgs + "/lib");
      modules = [
        ({
          config,
          lib,
          ...
        }: {
          config._module.check = false;
          config.system.stateVersion = config.system.nixos.release;
          # Set by the Nixpkgs flake's lib.nixosSystem.
          config.nixpkgs.flake.source = nixpkgs;
          options._module.args = lib.mkOption {
            internal = true;
          };
        })
      ];
    }).options;
  # Declarations relative to the Nixpkgs source, like other flake inputs.
  relative = declaration: let
    match = builtins.match "(${builtins.storeDir}/[^/]+)/(.*)" (toString declaration);
  in
    if match != null && builtins.elemAt match 0 == source
    then builtins.elemAt match 1
    else declaration;
  documentation = import (tooling + "/nixos/lib/make-options-doc") {
    pkgs = import tooling {inherit system;};
    lib = import (tooling + "/lib");
    inherit options;
    warningsAreErrors = false;
    transformOptions = option: option // {declarations = map relative option.declarations;};
  };
in
  builtins.unsafeDiscardStringContext (builtins.toJSON documentation.optionsNix)
