# A service that uses a PostgreSQL cluster as one of its clients: it peers
# with the cluster on the mesh, and Envoy in its workload takes its
# connections at localhost to the primary that Patroni reports. The
# connections leave from the service's own mesh address, by which the
# cluster recognizes it. PgBouncer, when enabled, pools them in front of
# Envoy.
#
# The members' common name alone does not lead libpq to the primary: when
# `target_session_attrs` turns down a session, libpq goes on to the next host
# of the connection string, not to the next address of the name.
{
  top,
  name,
  client,
  service,
}: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
  own = config.idr.postgresql-client.${name};
  bouncer = own.pgbouncer;
  suffix =
    if builtins.match "[A-Za-z0-9_-]{1,40}" name != null
    then name
    else builtins.substring 0 16 (builtins.hashString "sha256" name);
  proxyUnit = "postgresql-${suffix}";
  bouncerUnit = "pgbouncer-${suffix}";
  bouncerFile = "pgbouncer-${suffix}.ini";
  # The port that the service connects to.
  port =
    if bouncer.enable
    then bouncer.settings.pgbouncer.listen_port
    else own.port;
  # PgBouncer admits the client's role alone, as the cluster does; only the
  # workload reaches its loopback addresses.
  users = pkgs.writeText "pgbouncer-${service.id}-${suffix}-users" "\"${lib.replaceStrings ["\""] ["\"\""] name}\" \"\"\n";
  primary = import ./primary.nix service;
  envoy = top.self.packages.${pkgs.stdenv.hostPlatform.system}.envoy;
  inherit (own) replicas;
  # The primary always fails /replica. Envoy normally spills a fraction of
  # traffic to the next priority below 72% health, even with a good reader.
  readers = lib.recursiveUpdate (import ./primary.nix (service // {replicaLag = replicas.maxLag;})) {
    load_assignment.policy.overprovisioning_factor = 1000000;
  };
  fallback = {
    name = "${readers.name}-fallback";
    lb_policy = "CLUSTER_PROVIDED";
    cluster_type = {
      name = "envoy.clusters.aggregate";
      typed_config = {
        "@type" = "type.googleapis.com/envoy.extensions.clusters.aggregate.v3.ClusterConfig";
        clusters = [readers.name primary.name];
      };
    };
  };
  listener = endpoint: target: address: {
    name = address + lib.optionalString (endpoint != own.port) "-replicas";
    address.socket_address = {
      inherit address;
      port_value = endpoint;
    };
    filter_chains = [
      {
        filters = [
          {
            name = "envoy.filters.network.tcp_proxy";
            typed_config = {
              "@type" = "type.googleapis.com/envoy.extensions.filters.network.tcp_proxy.v3.TcpProxy";
              stat_prefix = "postgresql" + lib.optionalString (endpoint != own.port) "_replicas";
              cluster = target.name;
              idle_timeout = "0s";
            };
          }
        ];
      }
    ];
  };
  proxy = pkgs.writeText "postgresql-${service.id}.json" (builtins.toJSON {
    static_resources = {
      listeners = let
        addresses = ["127.0.0.1" "::1"];
      in
        map (listener own.port primary) addresses
        ++ lib.optionals replicas.enable (map (listener replicas.port (
            if replicas.fallbackToPrimary
            then fallback
            else readers
          ))
          addresses);
      clusters = [primary] ++ lib.optionals replicas.enable ([readers] ++ lib.optional replicas.fallbackToPrimary fallback);
    };
  });
  # Wait for the listener even when the cluster is still electing its primary.
  wait = pkgs.writers.writeNu "wait-for-envoy" ''
    def main [port: int] {
      loop {
        if (^${lib.getExe' pkgs.netcat-openbsd "nc"} -z 127.0.0.1 $port | complete).exit_code == 0 { return }
        sleep 100ms
      }
    }
  '';
in {
  _class = "service";
  key = "${toString ./client.nix}#${service.prefix}#${service.id}#${name}";
  imports = [service.peer ./client-options.nix];

  config = {
    assertions = [
      {
        assertion = config.idr.mesh.id == client.meshId && config.idr.mesh.ipv6Prefix == service.prefix;
        message = "The module of idr.postgresql.clients.${name} is for the service ${client.meshId} in the cluster's mesh cluster.";
      }
    ];

    idr.postgresql-client.${name} = {
      replicas.url = lib.mkIf replicas.enable "postgresql://${lib.escapeURL name}@localhost:${toString replicas.port}/${lib.escapeURL client.database}";
      host = "localhost";
      port = lib.mkDefault service.port;
      inherit (client) database;
      user = name;
      url = "postgresql://${lib.escapeURL name}@localhost:${toString port}/${lib.escapeURL client.database}";
      environment = {
        PGHOST = "localhost";
        PGPORT = toString port;
        PGDATABASE = client.database;
        PGUSER = name;
      };
      pgbouncer.settings = {
        pgbouncer = lib.mapAttrs (_: lib.mkDefault) {
          listen_addr = "127.0.0.1,::1";
          listen_port = 6432;
          auth_type = "trust";
          auth_file = "${users}";
          pool_mode = "transaction";
          # After a failed login, as during a failover, new clients fail
          # until PgBouncer tries again; Envoy has the new primary within
          # seconds.
          server_login_retry = 1;
        };
        databases."*" = lib.mkDefault "host=127.0.0.1 port=${toString own.port}";
      };
    };

    # A service with several clusters' modules sets these itself.
    systemd.service = {
      environment = lib.mapAttrs (_: lib.mkDefault) own.environment;
      after = map (unit: "${config.systemd.unitName}-${unit}.service") ([proxyUnit] ++ lib.optional bouncer.enable bouncerUnit);
    };

    idr.mesh.units = [proxyUnit] ++ lib.optional bouncer.enable bouncerUnit;
    systemd.services = lib.mkMerge [
      {
        ${proxyUnit} = {
          description = "Envoy to the primary of PostgreSQL ${service.id} for ${name}";
          serviceConfig = {
            Type = "exec";
            ExecStart = "${lib.getExe envoy} --disable-hot-restart --concurrency 1 -c ${proxy}";
            ExecStartPost = "${wait} ${toString own.port}";
            DynamicUser = true;
            Restart = "always";
            RestartSec = 2;
          };
        };
      }
      (lib.mkIf bouncer.enable {
        ${bouncerUnit} = {
          description = "PgBouncer to PostgreSQL ${service.id} for ${name}";
          reloadTriggers = [config.configData.${bouncerFile}.text];
          serviceConfig = {
            Type = "notify-reload";
            ExecStart = "${lib.getExe pkgs.pgbouncer} ${config.configData.${bouncerFile}.path}";
            DynamicUser = true;
            LimitNOFILE = 65536;
            Restart = "always";
            RestartSec = 2;
          };
        };
      })
    ];
    configData = lib.mkIf bouncer.enable {
      ${bouncerFile}.text = lib.generators.toINI {} bouncer.settings;
    };
  };
}
