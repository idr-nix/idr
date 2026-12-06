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
          idr.mesh.etcd.main = {
            ipv6Prefix = "fd5a:1c3e:9b27";
            endpoint = "http://localhost:2379";
          };
          system.services.first = {
            imports = [top.self.modules.service.mesh];
            idr.mesh.id = "222222222222";
            idr.mesh.peers."333333333333" = {inherit psk;};
            process.argv = ["/bin/true"];
          };
          system.services.second = {
            imports = [top.self.modules.service.mesh config.system.services.first.idr.mesh.peers."333333333333".module];
            idr.mesh.id = "333333333333";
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
  reverse = given.system.services.second.idr.mesh.peers;
  # A secret without its source is a file of the first service's machine alone.
  reference = machine {
    path = "/run/secrets/psk";
    group = "root";
    reloadTarget = "psk.target";
    restartTarget = "psk.target";
  };
in
  lib.assertMsg (lib.attrNames reverse == ["222222222222"]) "The peer's module must declare the service as the peer's peer."
  && lib.assertMsg (reverse."222222222222".psk.source.key == "password" && failed given == []) "The peer's module must pass the service's PSK on."
  && lib.assertMsg (failed reference != []) "The peer's module must refuse a PSK that carries no source."
