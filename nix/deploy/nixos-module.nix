{
  lib,
  config,
  ...
}: let
  rolling = config.idr.mesh.rollingActivationSeconds or null;
in {
  key = toString ./nixos-module.nix;
  options.idr.deploy.minimumActivationTimeout = lib.mkOption {
    type =
      # deploy-rs reads activationTimeout as a u16.
      lib.types.ints.u16
      // {
        merge = _: defs: lib.foldl' lib.max 0 (map (def: def.value) defs);
      };
    default = 0;
    description = ''
      Seconds that an activation of this machine can take, such as for
      draining services before a switch. Definitions merge to the largest.
      An explicit activationTimeout for the system profile must cover this time.
    '';
  };
  # Allow two minutes for local activation in addition to the mesh waits.
  config.idr.deploy.minimumActivationTimeout = lib.mkIf (rolling != null) (rolling + 120);
}
