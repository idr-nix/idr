{
  top,
  replicas ? true,
}: {
  lib,
  nodes,
  postgresqlFixture,
  ...
}: let
  inherit (postgresqlFixture) orders psk;
  id = "77a000000001";
  server = {
    imports = [
      top.self.modules.service.temporal
      nodes.alpha.system.services.orders.idr.postgresql.clients.temporal.module
    ];
    idr.mesh.id = id;
    idr.temporal = {
      postgresql.client = "temporal";
      settings.persistence.numHistoryShards = 4;
      replicas = lib.mkIf replicas {
        enable = true;
        inherit psk;
      };
    };
  };
in {
  imports = [(lib.modules.importApply ../../postgresql/checks/fixture.nix {inherit top;})];
  defaults.virtualisation.memorySize = lib.mkOverride 40 2560;
  nodes.alpha.system.services = {
    orders = {
      imports = [orders];
      idr.postgresql = {
        clients.temporal = {
          meshId = id;
          inherit psk;
        };
        databases.temporal_visibility.owner = "temporal";
      };
    };
    temporal = lib.mkIf replicas server;
  };
  nodes.beta.system.services.temporal = server;
}
