{
  projectRoot,
  projectRef,
  cluster,
  node,
}: let
  flake = builtins.getFlake projectRef;
  machines = flake.nixosConfigurations;
  controllers = builtins.filter (name:
    (machines.${name}.config.idr.etcd.clusters.${cluster}.rbac or null) != null)
  (builtins.attrNames machines);
  coordinator =
    if node != ""
    then node
    else if builtins.length controllers == 1
    then builtins.head controllers
    else throw "Expected one RBAC controller for etcd ${cluster}, found ${builtins.toJSON controllers}. Use --node to select the deployed coordinator.";
  inherit
    (import ./idr-target.nix {
      inherit projectRoot flake;
      node = coordinator;
    })
    target
    ;
in {
  target = {
    inherit coordinator;
    inherit (target) hostname sshOpts sshUser;
  };
}
