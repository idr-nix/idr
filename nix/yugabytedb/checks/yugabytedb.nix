# The main path: three nodes form a cluster from empty masters and apply the
# placement and the declared roles and databases. Applications on another
# machine log in through the mesh as their roles, with the environment that
# their client module gives them, each to its own database; the cluster
# refuses other logins, and a role that it no longer declares loses its
# login. Goose migrates a database through its client module alone. A person
# on alpha logs in through beta's ingress with an access token, as the role of
# the token's group. One node makes up for a missed backup, which brings a
# dropped database back. The collector gets the outcome of applying the
# declared objects and of the backup.
top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.yugabytedb = pkgs.testers.runNixOSTest ({
      meshFixture,
      yugabytedbFixture,
      nodes,
      ...
    }: let
      inherit (yugabytedbFixture) ids psk application;
      promql = import ../../telemetry/checks/promql.nix {inherit lib;};
      monitored = nodes.alpha.system.services.telemetry-collector.idr.telemetry.collector.inventory.sources.db-1;
      cluster = "${meshFixture.prefix}:55aa:55aa:55aa";
      sleeping = ["${pkgs.pkgsLinux.coreutils}/bin/sleep" "infinity"];
      gatewayId = "5e5e5e5e5e5e";
      typed = type: {"@type" = "type.googleapis.com/envoy.extensions.${type}";};
      # The identity provider's keys, which protect only test data.
      keys = pkgs.runCommand "yugabytedb-test-keys" {nativeBuildInputs = [pkgs.step-cli pkgs.jq];} ''
        mkdir $out && cd $out
        export STEPPATH=$TMPDIR/step
        step crypto jwk create public.json private.json --kty RSA --size 2048 --use sig --alg RS256 --no-password --insecure
        jq '{keys: [.]}' public.json > jwks.json
        chmod 0644 private.json
      '';
      python = pkgs.pkgsLinux.python3.withPackages (ps: [ps.cassandra-driver]);
      ycql = pkgs.pkgsLinux.writeText "ycql.py" ''
        import socket
        import sys

        from cassandra.cluster import Cluster

        address = socket.getaddrinfo(sys.argv[1], 9042, socket.AF_INET6)[0][4][0]
        cluster = Cluster([address], port=9042)
        session = cluster.connect()
        # The first read of a new table can take longer than the default of
        # ten seconds in a test's machine.
        session.default_timeout = 60
        session.execute("CREATE KEYSPACE IF NOT EXISTS events")
        session.execute("CREATE TABLE IF NOT EXISTS events.log (id int PRIMARY KEY, data text)")
        session.execute("INSERT INTO events.log (id, data) VALUES (1, 'stored')")
        assert session.execute("SELECT data FROM events.log WHERE id = 1").one().data == "stored"
        cluster.shutdown()
      '';
    in {
      imports = [
        (lib.modules.importApply ./fixture.nix {
          inherit top;
          placement = true;
        })
      ];
      name = "yugabytedb";

      nodes.alpha.system.services = lib.genAttrs yugabytedbFixture.names (_: {
        idr.yugabytedb = {
          clients.events = {
            meshId = ids.events;
            inherit psk;
            ycql = true;
          };
          clients.migrator = {
            meshId = "99aa99aa99aa";
            inherit psk;
            database = "events";
          };
          ysql.databases.events.owner = "migrator";
          ysql.roles.report = {
            options."CONNECTION LIMIT" = 5;
            password = {exec = "printf %s report-password";};
          };
          # As in the guide.
          ysql.databases.shop = {
            options.colocation = true;
            sql = ''
              CREATE EXTENSION IF NOT EXISTS pgcrypto;
              GRANT CONNECT ON DATABASE shop TO report;
              ALTER DEFAULT PRIVILEGES FOR ROLE shop IN SCHEMA public GRANT SELECT ON TABLES TO report;
              GRANT CONNECT ON DATABASE shop TO analysts;
              ALTER DEFAULT PRIVILEGES FOR ROLE shop IN SCHEMA public GRANT SELECT ON TABLES TO analysts;
            '';
          };
          # People of the group analysts, through the ingress.
          ysql.roles.analysts.options.LOGIN = true;
          gateways.public.hba = ["shop analysts jwt map=idp jwt_jwks_path=${keys}/jwks.json jwt_issuers=https://auth.example.test jwt_audiences=yugabyte jwt_matching_claim_key=groups"];
          settings.tserver.ysql_ident_conf_csv = ["idp analysts analysts"];
          backup.schedule = "yearly";
        };
        idr.envoy.gateways.public = {
          id = gatewayId;
          inherit psk;
          ingress.certificates.tls-ysql = ./fixtures/ysql.enc.json;
        };
      });
      # The person, outside the mesh.
      nodes.alpha = {
        imports = [
          (lib.modules.importApply ../../telemetry/checks/collector.nix {inherit top;})
          {system.services.db-1.imports = [(lib.modules.importApply ./alert-tests.nix {inherit cluster;})];}
        ];
        networking.extraHosts = "192.168.1.2 ysql.example.test";
        environment.systemPackages = [pkgs.postgresql_18 pkgs.step-cli];
      };
      nodes.beta = {nodes, ...}: let
        database = nodes.alpha.system.services.db-1.idr.yugabytedb;
      in {
        system.services = {
          shop = application ids.shop [database.clients.shop.module] sleeping;
          events = application ids.events [database.clients.events.module] sleeping;
          migrate = {
            imports = [top.self.modules.service.goose database.clients.migrator.module];
            idr.goose.migrationsDirs = [
              (pkgs.writeTextDir "001_topics.sql" ''
                -- +goose Up
                CREATE TABLE topics (name text PRIMARY KEY);
                GRANT SELECT ON topics TO events;
                INSERT INTO topics VALUES ('orders');
                -- +goose Down
                DROP TABLE topics;
              '')
            ];
          };
          # The ingress.
          gateway = {
            imports = [top.self.modules.service.envoy nodes.alpha.system.services.db-1.idr.envoy.gateways.public.module];
            idr.network.links.physical.publish.ysql = {
              proto = "tcp";
              sources = top.idr-lib.allNetworks;
              port = 5432;
            };
            idr.mesh = {
              id = gatewayId;
            };
            idr.envoy.resources.listeners = [
              {
                name = "postgresql";
                address.socket_address = {
                  address = "::";
                  port_value = 5432;
                  ipv4_compat = true;
                };
                listener_filters = [
                  {
                    name = "envoy.filters.listener.tls_inspector";
                    typed_config = typed "filters.listener.tls_inspector.v3.TlsInspector";
                  }
                ];
                filter_chain_matcher.matcher_tree = {
                  input = {
                    name = "server-name";
                    typed_config = typed "matching.common_inputs.network.v3.ServerNameInput";
                  };
                  custom_match = {
                    name = "domains";
                    typed_config."@type" = "type.googleapis.com/xds.type.matcher.v3.ServerNameMatcher";
                  };
                };
              }
            ];
          };
        };
        # As the base preset sets it.
        networking.firewall.filterForward = true;
      };

      # The standalone backup group comes from alert-tests.nix.
      testScript = assert promql.tested "db-1" nodes.alpha.system.services.db-1 (
        lib.genAttrs ["idr-yugabytedb-operations" "idr-yugabytedb-backup" "idr-yugabytedb-backup-${lib.replaceStrings [":"] ["-"] cluster}"]
        (name: monitored.alerts.${name})
      );
        meshFixture.script
        + yugabytedbFixture.script
        + ''
          import time

          def configuration_file(db):
              return f"/run/idr-yugabytedb-{db}-reconcile/configuration.prom"

          def backup_file(db):
              return f"/var/lib/private/idr-yugabytedb-{db}/backup.prom"

          # What the collector gets of a file, by metric. Every member names the
          # same cluster.
          def collected(db, file):
              copy = f"/run/idr-telemetry/files/{db}/{file.split('/')[-1]}"
              alpha.wait_until_succeeds(f"cmp {file} {copy}", timeout=30)
              samples = [line.split() for line in alpha.succeed(f"cat {copy}").splitlines() if not line.startswith("#")]
              cluster = '{idr_yugabytedb_cluster="${cluster}"}'
              return {metric.removeprefix("idr_yugabytedb_").removesuffix(cluster): int(value) for metric, value in samples}

          applied = {"configuration_pending_since_timestamp_seconds": 0}

          start_cluster()
          for service in ["shop", "events"]:
              beta.succeed(f"systemctl start {service}")
              wait_registered(beta, service)
          host = "${ids.db}.mesh"

          with subtest("the cluster forms with its placement and declared objects"):
              config = json.loads(alpha.succeed("idr-yugabytedb db-1 yb-admin get_universe_config"))
              blocks = config["replicationInfo"]["liveReplicas"]["placementBlocks"]
              assert sorted(block["cloudInfo"]["placementZone"] for block in blocks) == ["a", "b", "c"], blocks
              alpha.succeed("idr-yugabytedb db-2 ysqlsh -At -c \"SELECT rolcanlogin, shobj_description(oid, 'pg_authid') FROM pg_roles WHERE rolname = 'shop'\" | grep -x 't|managed by IDR'")
              alpha.succeed("idr-yugabytedb db-2 ysqlsh -At -d shop -c 'SELECT yb_is_database_colocated()' | grep -x t")

          with subtest("the collector sees the daemons, proxies and leader's replication counts"):
              files = "/run/idr-telemetry/files/db-*/yugabytedb.prom"
              alpha.wait_until_succeeds(f"grep -h '^idr_yugabytedb_scrape_success.* 1$' {files} | wc -l | grep -x 12", timeout=90)
              alpha.wait_until_succeeds(f"grep -h '^idr_yugabytedb_leaderless_tablets 0$' {files}", timeout=90)
              alpha.succeed(f"grep -h '^idr_yugabytedb_under_replicated_tablets ' {files}")
              for db in dbs:
                  assert collected(db, configuration_file(db)) == applied

          with subtest("an application logs in with its client module's environment"):
              assert f"PGHOST={host}" in environment("shop").split()
              beta.wait_until_succeeds(sql("shop", "CREATE TABLE orders (id int PRIMARY KEY, item text)"), timeout=60)
              beta.succeed(sql("shop", "INSERT INTO orders VALUES (1, 'book')"))
              beta.succeed(sql("shop", "SELECT item FROM orders WHERE id = 1") + " | grep -x book")

          with subtest("a person logs in through the ingress with an access token, as the role of its group"):
              beta.succeed("systemctl start gateway")
              wait_registered(beta, "gateway")
              now = int(alpha.succeed("date +%s"))
              token = alpha.succeed(f"echo '{{\"groups\": [\"analysts\"]}}' | step crypto jwt sign --key ${keys}/private.json --iss https://auth.example.test --aud yugabyte --sub alice --nbf {now - 60} --iat {now} --exp {now + 300}").strip()
              person = f"PGPASSWORD={token} psql 'host=ysql.example.test sslmode=verify-full sslrootcert=${./fixtures/ca.pem} sslnegotiation=direct dbname=shop user=analysts' -XAtq"
              alpha.wait_until_succeeds(f"{person} -c 'SELECT item FROM orders WHERE id = 1' | grep -x book", timeout=90)
              alpha.fail(f"{person} -c \"INSERT INTO orders VALUES (2, 'pen')\"")
              alpha.fail("PGPASSWORD=wrong psql 'host=ysql.example.test sslmode=verify-full sslrootcert=${./fixtures/ca.pem} sslnegotiation=direct dbname=shop user=analysts' -XAtq -c 'SELECT 1'")

          with subtest("YCQL for the client that may reach it"):
              beta.succeed(inside("${python}/bin/python ${ycql} " + host, "events"))
              beta.fail(inside(f"timeout 5 ${pkgs.pkgsLinux.python3}/bin/python -c 'import socket; socket.create_connection((\"{host}\", 9042), 3)'", "shop"))

          with subtest("Goose migrates YSQL at boot through the imported client"):
              beta.wait_for_unit("migrate.service")
              beta.succeed(sql("events", "SELECT name || ':' || tableowner FROM topics, pg_tables WHERE tablename = 'topics'") + " | grep -x orders:migrator")
              alpha.succeed("idr-yugabytedb db-1 ysqlsh -At -d events -c 'SELECT array_agg(version_id) FROM goose_db_version WHERE version_id > 0 AND is_applied' | grep -Fx '{1}'")

          with subtest("the cluster refuses other logins"):
              def login(service, variables, statement="SELECT 1"):
                  return inside(f"env PGHOST={host} PGPORT=5433 PGCONNECT_TIMEOUT=5 {variables} {ysqlsh} -w -c '{statement}'", service)
              beta.succeed(login("events", "PGUSER=events PGDATABASE=events"))
              beta.fail(login("events", "PGUSER=events PGDATABASE=shop"))
              beta.fail(login("events", "PGUSER=shop"))
              beta.fail(login("shop", "PGUSER=yugabyte PGPASSWORD=yugabyte"))
              # A password role, with the privileges that the database's SQL gives it.
              beta.succeed(login("shop", "PGUSER=report PGPASSWORD=report-password PGDATABASE=shop", "SELECT item FROM orders") + " | grep -x book")
              # A role that the module no longer declares loses its login.
              alpha.succeed("idr-yugabytedb db-1 ysqlsh -v ON_ERROR_STOP=1 -c \"CREATE ROLE gone LOGIN PASSWORD 'gone'\" -c \"COMMENT ON ROLE gone IS 'managed by IDR'\"")
              alpha.succeed("systemctl restart db-1-reconcile")
              assert collected("db-1", configuration_file("db-1")) == applied
              alpha.succeed("idr-yugabytedb db-1 ysqlsh -At -c \"SELECT rolcanlogin OR rolpassword IS NOT NULL FROM pg_authid WHERE rolname = 'gone'\" | grep -x f")

          with subtest("the wrapper finalizes an upgrade"):
              alpha.succeed("idr-yugabytedb db-1 yb-admin finalize_upgrade")

          with subtest("one node makes a missed backup once the mesh decides on the lease"):
              sets = "ls -d /var/lib/private/idr-yugabytedb-db-*/backups/*Z"
              alpha.fail(sets)
              timers = " ".join(f"{db}-backup.timer" for db in dbs)
              alpha.succeed(f"systemctl stop {timers}")
              alpha.succeed("touch -d '2 years ago' /var/lib/systemd/timers/stamp-db-{1,2,3}-backup.timer")
              # The backup units would start a stopped agent.
              alpha.succeed("systemctl freeze idr-mesh-agent")
              for db in dbs:
                  alpha.wait_until_succeeds(inside("cat /run/idr-mesh/leases/backup.json", db) + " | jq -e '.until <= now'", timeout=30)
              alpha.succeed(f"systemctl start {timers}")
              time.sleep(5)
              for db in dbs:
                  alpha.succeed(f"test $(systemctl show {db}-backup -P SubState) = condition")
                  # Every member expects the dump until it knows the lease.
                  alpha.wait_until_succeeds(f"grep '^idr_yugabytedb_backup_due_timestamp_seconds.* [1-9][0-9]*$' {backup_file(db)}", timeout=10)
              alpha.succeed("systemctl thaw idr-mesh-agent")
              # ysql_dump asks the leading master about each of a database's
              # 3000 functions in turn, which takes a busy host minutes.
              for db in dbs:
                  alpha.wait_until_succeeds(f"test $(systemctl show {db}-backup -P ActiveState) = inactive", timeout=300)
              [latest] = alpha.succeed(sets).split()
              outcomes = {db: collected(db, backup_file(db)) for db in dbs}
              [holder] = [db for db in dbs if f"/idr-yugabytedb-{db}/" in latest]
              dump = outcomes[holder]
              assert dump["backup_completed_timestamp_seconds"] > dump["backup_due_timestamp_seconds"] > 0, dump
              assert dump["backup_duration_seconds"] > 0, dump
              assert dump["backup_started_timestamp_seconds"] == dump["backup_failed_timestamp_seconds"] == 0, dump
              for db in dbs:
                  assert outcomes[db]["backup_triggered_timestamp_seconds"] > 0, outcomes
                  # A member whose wait for the lease's decision expired still
                  # expects the dump, which the holder's run satisfies.
                  assert outcomes[db]["backup_due_timestamp_seconds"] <= dump["backup_completed_timestamp_seconds"], outcomes
                  reported = {metric for metric, value in outcomes[db].items() if value != 0}
                  assert db == holder or reported - {"backup_due_timestamp_seconds"} == {"backup_triggered_timestamp_seconds"}, outcomes
              # The unit keeps the TRIGGER_UNIT of the timer's start.
              alpha.succeed("systemctl restart " + " ".join(f"{db}-backup" for db in dbs))
              assert alpha.succeed(sets).split() == [latest]
              assert {db: collected(db, backup_file(db)) for db in dbs} == outcomes

          with subtest("a backup brings a dropped database back"):
              alpha.succeed(f"test -s {latest}/globals.sql && grep -q book {latest}/shop.sql")
              alpha.succeed("idr-yugabytedb db-1 ysqlsh -c 'DROP DATABASE shop'")
              beta.fail(sql("shop", "SELECT 1"))
              alpha.succeed(f"idr-yugabytedb db-1 ysqlsh -v ON_ERROR_STOP=1 -f {latest}/shop.sql")
              beta.succeed(sql("shop", "SELECT item FROM orders WHERE id = 1") + " | grep -x book")
        '';
    });
  };
}
