# deploy-rs with the project's patches, and its `lib`, whose activations run
# the patched program.
{
  inputs,
  system,
  patches ? [],
}: let
  pkgs = inputs.nixpkgs.legacyPackages.${system};
  package = inputs.deploy-rs.packages.${system}.default.overrideAttrs (old: {
    patches =
      (old.patches or [])
      ++ [
        # Remote derivation copies should honor the same signature policy as local deployments.
        ./remote-build-signatures.patch
        ./remove-canary.patch
      ]
      ++ patches;
  });
in {
  inherit package;
  inherit ((inputs.deploy-rs.overlays.default (pkgs // {deploy-rs.deploy-rs = package;}) pkgs).deploy-rs) lib;
}
