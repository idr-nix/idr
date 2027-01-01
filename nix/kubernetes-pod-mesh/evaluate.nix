# A declaration without its controller, for IDR's own checks.
{
  top,
  lib,
}: let
  evaluate = pkgs: declaration:
    (lib.evalModules {
      modules = [
        (import ./declaration.nix {
          inherit (top) idr-lib;
          inherit pkgs;
          evaluateFor = system: evaluate top.inputs.nixpkgs.legacyPackages.${system} declaration;
        })
        declaration
      ];
    }).config;
in
  evaluate
