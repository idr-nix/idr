# What an application's service learns of the YugabyteDB clusters that it
# uses as a client.
_: {lib, ...}: let
  inherit (lib) mkOption types;
  readOnly = type: description:
    mkOption {
      inherit type description;
      readOnly = true;
    };
in {
  _class = "service";
  key = toString ./client-options.nix;

  options.idr.yugabytedb-client = mkOption {
    type = types.attrsOf (types.submodule {
      options = {
        host = readOnly types.str "The cluster's mesh name, `<id>.mesh`, which resolves to its ready nodes.";
        port = readOnly types.port "The YSQL port.";
        user = readOnly types.str "The YSQL role that the application logs in as, without a password.";
        database = readOnly types.str "The database that the application connects to.";
        url = readOnly types.str "The connection as a URL, `postgresql://<user>@<host>:<port>/<database>`.";
        ycqlPort = readOnly (types.nullOr types.port) "The YCQL port, when the client may reach YCQL; null otherwise.";
        environment = readOnly (types.attrsOf types.str) "`PGHOST`, `PGPORT`, `PGUSER` and `PGDATABASE` for libpq, which the service's main unit has; for its other units, which run in its workload when listed in `idr.mesh.units`.";
      };
    });
    default = {};
    description = "The YugabyteDB clusters that this service uses, by the names of its clients there, as `idr.yugabytedb.clients.<name>.module` sets them.";
  };
}
