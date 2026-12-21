# A service that imports the module that its peer has for it declares that
# peer with the same PSK; a PSK that is a reference cannot be passed on.
# Evaluated only.
{
  top,
  lib,
  system,
}: let
  machine = psk:
    (top.inputs.nixpkgs.lib.nixosSystem {
      inherit system;
      specialArgs = {inherit (top) inputs;};
      modules = [
        ({config, ...}: {
          imports = builtins.attrValues {inherit (top.self.modules.nixos) mesh sops secrets systemd;};
          system.stateVersion = "26.11";
          idr.mesh.etcd.main = {
            ipv6Prefix = "fd5a:1c3e:9b27";
            endpoint = "http://localhost:2379";
          };
          system.services.plain = {
            process.argv = ["/bin/true"];
            services.nested = {
              idr.mesh.id = "444444444444";
              idr.mesh.peers."333333333333" = {inherit psk;};
              idr.preset.enable = false;
            };
          };
          system.services.off = {
            process.argv = ["/bin/true"];
            idr.mesh = {
              id = "555555555555";
              enable = false;
              units = ["worker"];
            };
          };
          system.services.first = {
            idr.mesh.id = "222222222222";
            idr.mesh.peers."333333333333" = {inherit psk;};
            process.argv = ["/bin/true"];
          };
          system.services.second = {
            imports = [
              config.system.services.first.idr.mesh.peers."333333333333".module
              config.system.services.plain.services.nested.idr.mesh.peers."333333333333".module
            ];
            process.argv = ["/bin/true"];
          };
        })
      ];
    })
    .config;
  failed = config: lib.filter (assertion: !assertion.assertion) config.system.services.second.assertions;
  source = {
    sopsFile = ./fixtures/rbac-project/nix/machine/mesh-host/mesh-etcd.enc.json;
    key = "password";
  };
  given = machine source;
  services = given.system.services;
  reverse = given.system.services.second.idr.mesh.peers;
  # A secret without its source is a file of the first service's machine alone.
  reference = machine {
    path = "/run/secrets/psk";
    group = "root";
    reloadTarget = "psk.target";
    restartTarget = "psk.target";
  };
in
  lib.assertMsg (lib.any (a: !a.assertion && lib.hasInfix "Mesh workloads require idr.mesh.enable" a.message) given.assertions) "A machine with mesh disabled must refuse active workloads."
  && lib.assertMsg (!services.plain.idr.mesh.enable && !services.plain.idr.preset.enable && !(given.systemd.services.plain.serviceConfig ? Slice)) "An ordinary service must retain its defaults."
  && lib.assertMsg (services.first.idr.preset.enable && services.plain.services.nested.idr.mesh.enable && !services.plain.services.nested.idr.preset.enable) "Mesh IDs activate nested workloads and permit preset overrides."
  && lib.assertMsg (!services.off.idr.preset.enable && services.off.idr.network.units == [] && !(given.systemd.services ? off-worker)) "A disabled mesh must not change service placement or add helpers."
  && lib.assertMsg (services.second.idr.mesh.enable && services.second.idr.mesh.id == "333333333333") "The imported peers must supply the receiving service's mesh ID."
  && lib.assertMsg (lib.attrNames reverse == ["222222222222" "444444444444"]) "The imported peers must declare both services as peers."
  && lib.assertMsg (reverse."222222222222".psk.source.key == "password" && failed given == []) "The peer's module must pass the service's PSK on."
  && lib.assertMsg (failed reference != []) "The peer's module must refuse a PSK that carries no source."
