# A collector for checks, imported by path: the modular service
# telemetry-collector sleeps in a network namespace of its own and is the
# machine's collector, so that the machine builds the legs and copies the
# files that a real collector would read.
#
# Given a mesh ID, it is a mesh workload, as a real collector is: its
# namespace and the namespace's entries come from the mesh. Without one, as
# on machines without the mesh, a unit of its own creates the namespace with
# ip-netns, and the module declares it.
{
  top,
  meshId ? null,
}: {
  lib,
  pkgs,
  ...
}: let
  name = "telemetry-collector";
  namespace = "/run/netns/${name}";
  netns = "${name}-netns";
  ip = lib.getExe' pkgs.iproute2 "ip";
in {
  imports = [top.self.modules.nixos.telemetry];

  config = lib.mkMerge [
    {
      system.services.${name} = {
        imports = [top.self.modules.service.telemetry] ++ lib.optional (meshId != null) top.self.modules.service.mesh;
        process.argv = [(lib.getExe' pkgs.coreutils "sleep") "infinity"];
        systemd.service.serviceConfig.DynamicUser = true;
        idr.telemetry.collector.enable = true;
      };
    }
    (
      if meshId != null
      then {system.services.${name}.idr.mesh.id = meshId;}
      else {
        system.services.${name}.systemd.service = {
          wants = ["${netns}.service"];
          after = ["${netns}.service"];
          partOf = ["${netns}.service"];
          serviceConfig.NetworkNamespacePath = namespace;
        };
        # Removed once nothing wants it, as the mesh's namespaces are.
        systemd.services.${netns} = {
          description = "Network namespace of the telemetry test collector";
          unitConfig.StopWhenUnneeded = true;
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
            ExecStart = ["-${ip} netns delete ${name}" "${ip} netns add ${name}" "${ip} -n ${name} link set lo up"];
            ExecStop = "${ip} netns delete ${name}";
          };
        };
        idr.telemetry = {
          namespaces.${namespace} = {
            unit = "${netns}.service";
            private = true;
          };
          unitNamespaces."${name}.service" = namespace;
        };
      }
    )
  ];
}
