{
  top,
  id,
  name,
  client,
  peer,
  port,
  backend,
  patroniPort,
}: {
  lib,
  config,
  systemdPackage,
  ...
}: let
  inherit (lib) types mkOption;
  pg = backend == "postgresql";
  local = config.idr.documentdb-client.${name};
  secret = "documentdb-${name}";
  password = config.idr.secrets.${secret};
  envoy = top.self.packages.${systemdPackage.stdenv.hostPlatform.system}.envoy;
  pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
  proxy = "documentdb-${builtins.substring 0 12 (builtins.hashString "sha256" name)}";
  hostname = "${id}.mesh";
  cluster = import ./upstream.nix {inherit id port patroniPort;};
  file = pkgs.writeText "${proxy}.json" (builtins.toJSON {
    static_resources = {
      listeners = [
        {
          name = proxy;
          address.socket_address = {
            address = "127.0.0.1";
            port_value = local.port;
          };
          filter_chains = [
            {
              filters = [
                {
                  name = "envoy.filters.network.tcp_proxy";
                  typed_config = {
                    "@type" = "type.googleapis.com/envoy.extensions.filters.network.tcp_proxy.v3.TcpProxy";
                    stat_prefix = proxy;
                    cluster = cluster.name;
                    idle_timeout = "0s";
                  };
                }
              ];
            }
          ];
        }
      ];
      clusters = [cluster];
    };
  });
  read = type: description:
    mkOption {
      inherit type description;
      readOnly = true;
    };
in {
  _class = "service";
  key = "${toString ./client.nix}#${id}#${name}";
  imports = [peer];
  options.idr.documentdb-client.${name} = {
    backend = read types.str "Database backend.";
    user = read types.str "DocumentDB login.";
    database = read types.str "Logical DocumentDB database.";
    password = read top.idr-lib.types.secret "Runtime password file.";
    url = read types.str "MongoDB driver URL without credentials.";
    port = mkOption {
      type = types.port;
      default = port;
      description = "Local Envoy port for PostgreSQL, or the gateway port for YugabyteDB.";
    };
  };
  config = {
    assertions = [
      {
        assertion = !pg || lib.all (other: other.backend != "postgresql" || other.port != local.port) (lib.attrValues (removeAttrs config.idr.documentdb-client [name]));
        message = "Give each PostgreSQL DocumentDB gateway a unique local port. ${name} uses ${toString local.port}.";
      }
      {
        assertion = config.idr.mesh.id == client.meshId;
        message = "DocumentDB client ${name} belongs to ${client.meshId}.";
      }
    ];
    idr.secrets.${secret} = top.idr-lib.secretSourceOf client.password;
    idr.secrets-used = [password];
    idr.secrets-restarts = [password.restartTarget];
    systemd.service.serviceConfig.SupplementaryGroups = [password.group];
    idr.documentdb-client.${name} = {
      inherit backend password;
      inherit (client) database;
      user = name;
      url =
        (
          if pg
          then "mongodb://127.0.0.1:${toString local.port}"
          else "mongodb+srv://seed.${hostname}"
        )
        + "/${lib.escapeURL client.database}?authSource=admin&authMechanism=SCRAM-SHA-256&retryWrites=false";
    };
    idr.mesh.srv = lib.mkIf (!pg) {${id}."_mongodb._tcp.seed" = port;};
    idr.mesh.units = lib.optional pg proxy;
    systemd.services = lib.mkIf pg {
      ${proxy} = {
        description = "Route DocumentDB traffic to the PostgreSQL primary";
        serviceConfig = {
          DynamicUser = true;
          Restart = "always";
          RestartSec = 2;
          ExecStart = "${lib.getExe envoy} --disable-hot-restart --concurrency 1 -c ${file}";
        };
      };
    };
  };
}
