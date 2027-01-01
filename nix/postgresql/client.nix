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
  monitor = bouncer.exporter.enable;
  suffix =
    if builtins.match "[A-Za-z0-9_-]{1,40}" name != null
    then name
    else builtins.substring 0 16 (builtins.hashString "sha256" name);
  proxyUnit = "postgresql-${suffix}";
  bouncerUnit = "pgbouncer-${suffix}";
  # Rolling restarts give turns to the application's main unit alone.
  inTurn = config.idr.mesh.rolling.enable;
  # PgBouncer rereads its file before the application's turn, in which Envoy
  # moves to another port: such a change names another file. Without turns,
  # Envoy moves in the switch, as PgBouncer rereads its file.
  bouncerFile = "pgbouncer-${suffix}${lib.optionalString inTurn "-${toString own.port}"}.ini";
  helpers = [proxyUnit] ++ lib.optional bouncer.enable bouncerUnit;
  replaced = lib.optional inTurn proxyUnit ++ lib.optional bouncer.enable bouncerUnit;
  unitOf = helper: "${config.systemd.unitName}-${helper}.service";
  # The port that the service connects to.
  port =
    if bouncer.enable
    then bouncer.settings.pgbouncer.listen_port
    else own.port;
  statsUser = "idr_stats_${top.idr-lib.shortHash 12 name}";
  users =
    pkgs.writeText "pgbouncer-${service.id}-${suffix}-users"
    ("\"${lib.replaceStrings ["\""] ["\"\""] name}\" \"\"\n" + lib.optionalString monitor "\"${statsUser}\" \"\"\n");
  # stats_users restricts console commands only. A database with a forced
  # user would otherwise accept the exporter login for queries, too.
  hba = pkgs.writeText "pgbouncer-${suffix}.hba" ''
    host pgbouncer ${statsUser} 127.0.0.1/32 trust
    host pgbouncer ${statsUser} ::1/128 trust
    host all ${statsUser} all reject
    local all ${statsUser} reject
    host all all all trust
    local all all trust
  '';
  ini = bouncer.settings.pgbouncer;
  settings =
    bouncer.settings
    // lib.optionalAttrs monitor {
      pgbouncer =
        ini
        // {
          stats_users = lib.concatStringsSep "," (lib.filter (s: s != "") [(ini.stats_users or "") statsUser]);
        };
    };
  primary = import ./primary.nix service;
  envoy = top.self.packages.${pkgs.stdenv.hostPlatform.system}.envoy;
  systemctl = lib.getExe' systemdPackage "systemctl";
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
  proxyCommand = "${lib.getExe envoy} --disable-hot-restart --concurrency 1 -c ${proxy}";
  # The settings that PgBouncer's source marks CF_NO_RELOAD.
  # A reload can keep an old auth_file user eligible for trust logins.
  # Replace the pool when its dedicated stats login appears or disappears.
  startOnly = builtins.toJSON ((lib.intersectAttrs (lib.genAttrs [
      "disable_pqexec"
      "job_name"
      "listen_addr"
      "listen_backlog"
      "listen_port"
      "pidfile"
      "pkt_buf"
      "resolv_conf"
      "service_name"
      "so_reuseport"
      "track_extra_parameters"
      "unix_socket_dir"
      "unix_socket_group"
      "unix_socket_mode"
      "user"
    ] (_: null))
    ini)
  // lib.optionalAttrs monitor {inherit statsUser;});
  # The application's start replaces a helper of another definition. Until
  # then, as while it waits for its turn, it needs the running one. With
  # PartOf, a helper would restart also when the turn is refused.
  replace = pkgs.writers.writeNu "idr-postgresql-client-replace" ''
    def main [...units: string] {
      let old = $units | where {|unit| outdated $unit}
      if ($old | is-empty) { return }
      # One can take over the port of the other.
      ^${systemctl} stop ...$old
      ^${systemctl} start ...$old
    }

    def outdated [unit: string] {
      let process = ^${systemctl} show --value --property=MainPID $unit | str trim
      if $process == "0" { return false }
      let started = try { open --raw $"/proc/($process)/root/run/credentials/($unit)/definition" } catch { "unknown" }
      not (open --raw $"/etc/systemd/system/($unit)" | str contains $"definition:($started)")
    }
  '';
  replaceable = helper: {
    # NixOS does not reload a unit that it leaves running with another
    # definition: without turns, PgBouncer would miss Envoy's new port.
    restartIfChanged = !inTurn;
    # The definition that this process started with, for `replace`. A copy of
    # the unit's file could be newer: a deployment changes the file seconds
    # before systemd rereads it.
    serviceConfig.SetCredential = [
      "definition:${builtins.hashString "sha256" (builtins.toJSON [
        (removeAttrs helper.config.serviceConfig ["SetCredential"])
        helper.config.environment
        helper.config.restartTriggers
      ])}"
    ];
  };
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
  imports = [
    service.peer
    ./client-options.nix
    (lib.modules.importApply ./pgbouncer-exporter.nix {inherit top name bouncerUnit statsUser;})
  ];

  config = {
    assertions = [
      {
        assertion = config.idr.mesh.id == client.meshId && config.idr.mesh.ipv6Prefix == service.prefix;
        message = "The module of idr.postgresql.clients.${name} is for the service ${client.meshId} in the cluster's mesh cluster.";
      }
      {
        assertion = !monitor || (bouncer.enable && ini.auth_type == "hba" && ini.auth_file == toString users && ini.auth_hba_file == toString hba && !lib.elem statsUser (map lib.trim (lib.splitString "," (ini.admin_users or ""))));
        message = "Enable PgBouncer for ${name} and leave its auth_type, auth_file and auth_hba_file to IDR. The exporter needs a dedicated statistics user outside admin_users.";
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
        pgbouncer = lib.mapAttrs (_: lib.mkDefault) ({
            listen_addr = "127.0.0.1,::1";
            listen_port = 6432;
            auth_type =
              if monitor
              then "hba"
              else "trust";
            auth_file = "${users}";
            pool_mode = "transaction";
            # After a failed login, as during a failover, new clients fail
            # until PgBouncer tries again; Envoy has the new primary within
            # seconds.
            server_login_retry = 1;
          }
          // lib.optionalAttrs monitor {auth_hba_file = "${hba}";});
        databases."*" = lib.mkDefault "host=127.0.0.1 port=${toString own.port}";
      };
    };

    # A service with several clusters' modules sets these itself.
    systemd.service = main: {
      environment = lib.mapAttrs (_: lib.mkDefault) own.environment;
      after = map unitOf helpers;
      restartTriggers =
        lib.throwIf (replaced != [] && main.config.reloadIfChanged)
        "The PostgreSQL client ${name} of ${config.systemd.unitName} needs a service that a deployment restarts: use reloadTriggers in place of reloadIfChanged."
        (lib.optional inTurn proxyCommand ++ lib.optionals bouncer.enable [(lib.getExe pkgs.pgbouncer) startOnly]);
      serviceConfig.ExecStartPre = lib.mkIf (replaced != []) (lib.mkBefore ["+${replace} ${lib.concatMapStringsSep " " unitOf replaced}"]);
    };

    idr.mesh.units = helpers;
    # A session needs the primary, which can be the member that is not ready.
    idr.mesh.peers.${service.id}.dependency = lib.mkDefault true;
    systemd.services = lib.mkMerge [
      {
        ${proxyUnit} = {
          imports = lib.optional inTurn replaceable;
          description = "Envoy to the primary of PostgreSQL ${service.id} for ${name}";
          serviceConfig = {
            Type = "exec";
            ExecStart = proxyCommand;
            ExecStartPost = "${wait} ${toString own.port}";
            DynamicUser = true;
            Restart = "always";
            RestartSec = 2;
          };
        };
      }
      (lib.mkIf bouncer.enable {
        ${bouncerUnit} = {
          imports = [replaceable];
          description = "PgBouncer to PostgreSQL ${service.id} for ${name}";
          restartTriggers = [startOnly];
          reloadTriggers = [config.configData.${bouncerFile}.text];
          serviceConfig = {
            Type = "notify-reload";
            ExecStart = "${lib.getExe pkgs.pgbouncer} ${config.configData.${bouncerFile}.path}";
            # SIGTERM would wait for every client to disconnect, also those of
            # the application's other units, which keep their connections.
            KillSignal = "SIGINT";
            TimeoutStopSec = 10;
            DynamicUser = true;
            LimitNOFILE = 65536;
            Restart = "always";
            RestartSec = 2;
          };
        };
      })
    ];
    configData = lib.mkIf bouncer.enable {
      ${bouncerFile}.text = lib.generators.toINI {} settings;
    };
  };
}
