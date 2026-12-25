# How the RBAC controller of a cluster reaches it, and the helpers that act for
# the controller: through the member on this machine, inside its network
# namespace, or over HTTPS from the uplink's.
{
  top,
  lib,
  config,
}: cluster: rbac: let
  physical = config.idr.network.physical.units;
  network = config.idr.network;
  inherit (import ./host-names.nix {inherit top;}) namespace serves rbacGroup;
  local = rbac.endpoints == [];
  # One is enough: Raft forwards what the others have to decide.
  member = lib.take 1 (top.idr-lib.concatMapServices (unit: service: let
    instance = service.idr.etcd or {};
  in
    lib.optional ((instance.mode or null) == "host" && instance.cluster == cluster && (serves instance).http) (instance // {inherit unit;}))
  config.system.services);
in {
  inherit local;
  reachable = !local || member != [];
  endpoints =
    if local
    then map (instance: "http://[::1]:${toString instance.clientPort}") member
    else map (endpoint: "https://${top.idr-lib.normalizeHost endpoint.domain}:${toString endpoint.port}") rbac.endpoints;
  client = unit:
    if !local
    then physical.client unit
    else
      lib.mkMerge [
        unit
        {
          wants = [network.prepareUnit];
          after = [network.prepareUnit] ++ map (instance: "${instance.unit}.service") member;
          serviceConfig = {
            NetworkNamespacePath = map (instance: "/run/idr-network/namespaces/${namespace instance}/namespace") member;
            InaccessiblePaths = ["-/run/nscd"];
            Group = rbacGroup;
          };
        }
      ];
}
