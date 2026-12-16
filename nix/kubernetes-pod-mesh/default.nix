{
  lib,
  idr-lib,
}: pkgs: declaration:
(lib.evalModules {
  modules = [(import ./declaration.nix {inherit idr-lib pkgs;}) declaration];
}).config
// {
  # Module for the binding controller, which waits for the same declaration.
  controller.idr.kubernetes-pod-mesh = {inherit declaration;};
}
