# What a service that uses PostgreSQL clusters connects with, by its client
# names in them.
{
  config,
  lib,
  ...
}: let
  inherit (lib) mkOption types;
in {
  _class = "service";
  key = toString ./client-options.nix;

  config.assertions = [
    {
      assertion = lib.allUnique (lib.concatLists (lib.mapAttrsToList (_: client:
        [client.port]
        ++ lib.optional client.replicas.enable client.replicas.port
        ++ lib.optional client.pgbouncer.enable (lib.toIntBase10 (toString (client.pgbouncer.settings.pgbouncer.listen_port or 6432)))
        ++ lib.optional client.pgbouncer.exporter.enable client.pgbouncer.exporter.port)
      config.idr.postgresql-client));
      message = "idr.postgresql-client of service ${config.systemd.unitName}: give each cluster's Envoy, PgBouncer and exporter a port of its own.";
    }
  ];

  options.idr.postgresql-client = mkOption {
    type = types.attrsOf (types.submodule {
      options = {
        host = mkOption {
          type = types.str;
          readOnly = true;
          description = "Host to connect to, `localhost`, where Envoy in the service's workload takes the connections to the primary, or PgBouncer in front of it.";
        };
        port = mkOption {
          type = types.port;
          description = "Envoy's port on the workload's loopback addresses; two clusters need two. By default the cluster's port. A change restarts the application. Only with PgBouncer and without `idr.mesh.rolling` does the application keep running, and PgBouncer reloads.";
        };
        replicas = {
          enable = lib.mkEnableOption "a separate loopback listener for read replicas";
          port = mkOption {
            type = types.port;
            default = 5433;
            description = "Port of the reader listener.";
          };
          maxLag = mkOption {
            type = types.strMatching "[0-9]+(kB|MB|GB|TB|B)?";
            default = "16MB";
            description = "Maximum WAL lag for Patroni's replica health check.";
          };
          fallbackToPrimary = mkOption {
            type = types.bool;
            default = true;
            description = "Send new reader connections to the primary when no replica qualifies.";
          };
          url = mkOption {
            type = types.str;
            readOnly = true;
            description = "PostgreSQL connection URL for the enabled reader listener, bypassing PgBouncer.";
          };
        };
        pgbouncer = {
          enable = lib.mkEnableOption "PgBouncer in the service's workload, in front of Envoy, which `url` and `environment` then lead to";
          exporter = {
            enable = lib.mkEnableOption "Prometheus metrics from this PgBouncer's read-only statistics console";
            port = mkOption {
              type = types.ints.between 1 65535;
              default = 9127;
              description = "HTTP port of the PgBouncer exporter on the application's loopback interface.";
            };
          };
          settings = mkOption {
            type = types.attrsOf (types.attrsOf (types.oneOf [types.int types.str]));
            default = {};
            example = {
              pgbouncer = {
                pool_mode = "session";
                default_pool_size = 40;
              };
            };
            description = ''
              PgBouncer's configuration file by section; a boolean is `0` or
              `1`. By default PgBouncer listens on the workload's loopback
              addresses at port 6432, admits the client's role without a
              password, pools by transaction, and leads every database to
              Envoy. A change applies by a reload. A setting that PgBouncer
              reads only at its start, such as `listen_port`, restarts the
              application instead, and PgBouncer with it.
            '';
          };
        };
        database = mkOption {
          type = types.str;
          readOnly = true;
          description = "The client's database.";
        };
        user = mkOption {
          type = types.str;
          readOnly = true;
          description = "The client's role, which logs in without a password.";
        };
        url = mkOption {
          type = types.str;
          readOnly = true;
          description = "The connection as a URL, `postgresql://<user>@<host>:<port>/<database>`, at PgBouncer's port when it is enabled.";
        };
        environment = mkOption {
          type = types.attrsOf types.str;
          readOnly = true;
          description = "libpq's environment for the connection, `PGHOST`, `PGPORT`, `PGDATABASE` and `PGUSER`, which the module sets on the service's main unit; `PGPORT` is PgBouncer's when it is enabled.";
        };
      };
    });
    default = {};
    description = "The PostgreSQL clusters that the service uses, by its client names in them.";
  };
}
