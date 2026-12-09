# An application's service as a client of a YugabyteDB cluster: its mesh
# peer, and where and as whom it logs in. The cluster trusts the client's
# role from the client's mesh addresses, so there is no password.
{
  top,
  name,
  client,
  database,
}: {
  config,
  lib,
  ...
}: let
  own = config.idr.yugabytedb-client.${name};
in {
  _class = "service";
  key = "${toString ./client.nix}#${database.id}#${name}";
  imports = [
    (lib.modules.importApply ./client-options.nix top)
    database.peerModule
  ];

  config = {
    assertions = [
      {
        assertion = config.idr.mesh.id == client.meshId;
        message = "idr.yugabytedb.clients.${name}.module of the YugabyteDB service ${database.id} is for the service ${client.meshId}, not ${config.idr.mesh.id}.";
      }
    ];

    idr.yugabytedb-client.${name} = {
      host = "${database.id}.mesh";
      port = 5433;
      user = name;
      inherit (client) database;
      url = "postgresql://${lib.escapeURL name}@${own.host}:${toString own.port}/${lib.escapeURL client.database}";
      ycqlPort =
        if client.ycql
        then 9042
        else null;
      environment = {
        PGHOST = own.host;
        PGPORT = toString own.port;
        PGUSER = own.user;
        PGDATABASE = own.database;
      };
    };

    systemd.service.environment = lib.mapAttrs (_: lib.mkDefault) own.environment;
  };
}
