# The mesh takes CAP_NET_ADMIN, CAP_NET_RAW and CAP_SYS_ADMIN from every unit
# of a workload but those that a unit keeps, and refuses to let a unit that
# is not the workload's keep any. Evaluated only.
{
  top,
  lib,
  system,
}: let
  machine = keep:
    (top.inputs.nixpkgs.lib.nixosSystem {
      inherit system;
      specialArgs = {inherit (top) inputs;};
      modules = [
        {
          imports = builtins.attrValues {inherit (top.self.modules.nixos) mesh sops secrets systemd;};
          idr.mesh.enable = true;
          idr.mesh.etcd.main = {
            ipv6Prefix = "fd5a:1c3e:9b27";
            endpoint = "http://localhost:2379";
            username = "mesh";
            password.exec = "printf password";
          };
          system.services.app = {
            imports = [top.self.modules.service.mesh];
            idr.mesh = {
              id = "222222222222";
              units = ["worker" "helper"];
            };
            idr.network.keepCapabilities = keep;
            process.argv = ["/bin/app"];
            systemd.services.worker.serviceConfig.ExecStart = "/bin/worker";
            systemd.services.helper.serviceConfig.ExecStart = "/bin/helper";
          };
        }
      ];
    })
    .config;
  bound = config: unit: config.systemd.services.${unit}.serviceConfig.CapabilityBoundingSet;
  failed = config: map (assertion: assertion.message) (lib.filter (assertion: !assertion.assertion) config.system.services.app.assertions);
  everything = ["~CAP_NET_ADMIN CAP_NET_RAW CAP_SYS_ADMIN"];
  plain = machine {};
  keeping = machine {
    service = ["CAP_SYS_ADMIN" "CAP_NET_RAW" "CAP_NET_ADMIN"];
    services.worker = ["CAP_NET_RAW"];
  };
  stray = machine {services.ghost = ["CAP_NET_RAW"];};
in
  lib.assertMsg (lib.all (unit: bound plain unit == everything) ["app" "app-worker" "app-helper"] && failed plain == []) "By default, the mesh must take all three capabilities from every unit of the workload."
  && lib.assertMsg (bound keeping "app" == [] && bound keeping "app-worker" == ["~CAP_NET_ADMIN CAP_SYS_ADMIN"] && bound keeping "app-helper" == everything && failed keeping == []) "A unit must keep exactly the capabilities that it names, and the others none."
  && lib.assertMsg (lib.any (lib.hasInfix "idr.network.units does not list: ghost.") (failed stray)) "The mesh must refuse to let a unit outside the workload keep capabilities."
