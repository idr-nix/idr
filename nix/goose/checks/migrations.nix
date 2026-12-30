top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.goose = pkgs.testers.runNixOSTest ({
      postgresqlFixture,
      meshFixture,
      nodes,
      ...
    }: let
      inherit (postgresqlFixture) psk value;
      database = nodes.alpha.system.services.orders;
      clients = database.idr.postgresql.clients;
      password = value "demo +@:/?#%&";
      standalone = "aaaaaaaaaaaa";
      migrator = {
        imports = [top.self.modules.service.goose];
        idr.goose = {
          migrationsTable = "history";
          migrationsDirs = [
            (pkgs.writeTextDir "001_create.sql" ''
              -- +goose Up
              SELECT 1 / count(*) FROM pg_locks
                WHERE pid = pg_backend_pid() AND locktype = 'advisory' AND granted;
              CREATE TABLE entries (id int PRIMARY KEY);
              GRANT SELECT, INSERT ON entries TO shop;
              -- +goose Down
              DROP TABLE entries;
            '')
          ];
        };
      };
      amount = pkgs.writeTextDir "002_amount.sql" ''
        -- +goose Up
        ALTER TABLE entries ADD COLUMN amount int DEFAULT 10;
        -- +goose Down
        ALTER TABLE entries DROP COLUMN amount;
      '';
      conflict = pkgs.writeTextDir "003_conflict.sql" ''
        -- +goose Up
        SET TRANSACTION ISOLATION LEVEL REPEATABLE READ;
        UPDATE entries SET amount = amount + 1;
        -- +goose Down
        UPDATE entries SET amount = amount - 1;
      '';
      # Holds the entries until the migration waits for them. Its commit then
      # takes the migration's snapshot away.
      competitor = pkgs.writeText "competitor.sql" ''
        DO $$ BEGIN
          UPDATE entries SET amount = amount;
          WHILE NOT EXISTS (SELECT FROM pg_locks WHERE NOT granted) LOOP
            PERFORM pg_sleep(0.1);
          END LOOP;
        END $$;
      '';
      release = {
        systemd.service.environment.SHOP_RELEASE = "2";
        services.migrate.idr.goose = {
          migrationsDirs = [amount];
          connectTimeoutSeconds = 300;
        };
      };
    in {
      imports = [(lib.modules.importApply ../../postgresql/checks/fixture.nix {inherit top;})];
      name = "goose";

      nodes.alpha = {extendModules, ...}: let
        migration = driver: dbString: {
          imports = [migrator];
          idr.goose = {inherit driver dbString;};
        };
        invalid = {
          slash = migration "mysql" "shop:a/b@tcp(db:3306)/shop";
          question = migration "tidb" "shop:a?b@tcp(db:3306)/shop";
          hash = migration "starrocks" "shop:a#b@c@tcp(db:3306)/shop";
        };
        public = "shop@tcp(db:3306)/shop@west";
        maria = settings: {
          imports = [migrator cases.system.services.store.idr.mariadb.clients.schema.module];
          idr.network.join = "store";
          idr.goose = settings;
        };
        examples = {
          idr.network.namespaces.store = {};
          system.services =
            invalid
            // {
              valid = migration "mysql" public;
              store = {
                imports = [top.self.modules.service.mariadb];
                idr.network.join = "store";
                idr.dataDirs.default.path = "/srv/store";
                idr.mariadb.clients.schema = {
                  inherit password;
                  databases = {
                    shop = {};
                    "shop?west" = {};
                  };
                };
              };
              ambiguous = maria {};
              unknown = maria {database = "other";};
              selected = maria {database = "shop?west";};
              explicit = maria {
                driver = "mysql";
                dbString = public;
              };
            };
        };
        cases = (extendModules {modules = [examples];}).config;
        refused = name:
          lib.any (a: !a.assertion && lib.hasInfix "Keep passwords" a.message) cases.system.services.${name}.assertions
          && !(cases.systemd.services.${name}.environment ? GOOSE_DBSTRING);
      in {
        assertions = [
          {
            assertion =
              lib.all refused (lib.attrNames invalid)
              && lib.all (a: a.assertion) cases.system.services.valid.assertions
              && cases.systemd.services.valid.environment.GOOSE_DBSTRING == public;
            message = "Goose must reject inline MySQL passwords and allow @ in a database name.";
          }
          {
            assertion =
              lib.all (name: lib.any (a: !a.assertion && lib.hasInfix "idr.goose.database" a.message) cases.system.services.${name}.assertions) ["ambiguous" "unknown"]
              && lib.all (name: lib.all (a: a.assertion) cases.system.services.${name}.assertions) ["selected" "explicit"]
              && cases.systemd.services.selected.environment.GOOSE_DBSTRING == "schema@tcp(127.0.0.1:3306)/shop%%3Fwest"
              && cases.systemd.services.explicit.environment.GOOSE_DBSTRING == public
              && !(lib.elem "-password" cases.system.services.explicit.process.argv);
            message = "Goose must select a declared MariaDB database or respect an explicit connection and its own credentials.";
          }
        ];
        system.services.orders = {
          imports = [postgresqlFixture.orders];
          idr.postgresql = {
            clients.shop = {
              meshId = "777777777777";
              inherit psk;
            };
            clients.migrator = {
              meshId = "888888888888";
              database = "shop";
              inherit psk;
            };
            databases.shop.owner = "migrator";
            roles.migrator.password = password;
            patroni.settings.postgresql.pg_hba = ["host shop migrator all scram-sha-256"];
          };
          idr.mesh.peers.${standalone} = {
            inherit psk;
            inbound.postgresql = {
              proto = "tcp";
              port = 5432;
            };
          };
        };
        # Connect without the PostgreSQL client module, racing the nested job.
        system.services.schema = {
          imports = [migrator database.idr.mesh.peers.${standalone}.module];
          idr.goose = {
            dbString = "postgresql://migrator@${database.idr.mesh.id}.mesh:5432/shop?sslmode=disable";
            inherit password;
          };
        };
        specialisation.updated.configuration.system.services.schema.idr.goose.migrationsDirs = [amount conflict];
        system.services.local = {
          imports = [top.self.modules.service.goose];
          idr.goose = {
            driver = "sqlite3";
            dbString = "/var/lib/local/data.sqlite";
            migrationsDirs = [
              (pkgs.writeTextDir "001_local.sql" ''
                -- +goose Up
                CREATE TABLE local (id integer);
                -- +goose Down
                DROP TABLE local;
              '')
            ];
          };
          systemd.service.serviceConfig.StateDirectory = "local";
        };
      };
      nodes.beta = {
        system.services.shop = {config, ...}: let
          inherit (config.services) migrate;
        in {
          imports = [clients.shop.module postgresqlFixture.client];
          idr.mesh.rolling.enable = true;
          # Envoy can be listening while it still looks for the primary.
          idr.mesh.healthChecks.database.exec = [
            "${pkgs.pkgsLinux.postgresql_18}/bin/psql"
            "-Xqt"
            "-c"
            "SELECT id FROM entries LIMIT 0"
          ];
          services.migrate = {
            imports = [migrator clients.migrator.module];
            # The first boot of the database takes longer.
            idr.goose.connectTimeoutSeconds = lib.mkDefault 10;
            idr.postgresql-client.migrator.pgbouncer = {
              enable = true;
              # A session lock must never go through this transaction pool.
              settings.databases."*" = "host=127.0.0.1 port=1";
            };
          };
          systemd.service = {
            after = ["${migrate.systemd.unitName}.service"];
            serviceConfig.ExecCondition = lib.escapeShellArgs migrate.idr.goose.check;
          };
        };
        specialisation.updated.configuration.system.services.shop = release;
        specialisation.broken.configuration.system.services.shop = {
          imports = [release];
          services.migrate.idr.goose.migrationsDirs = [
            (pkgs.writeTextDir "004_broken.sql" ''
              -- +goose Up
              DROP TABLE entries;
              SELECT 1/0;
            '')
          ];
        };
      };

      testScript = ''
        ${meshFixture.script}
        ${postgresqlFixture.script}

        def history():
            return query(alpha, "SELECT string_agg(version_id::text, ',' ORDER BY version_id) FROM history WHERE version_id > 0 AND is_applied", "shop")

        def entries():
            return beta.wait_until_succeeds(client("shop", "SELECT id, amount FROM entries"), timeout=90).strip()

        def invocation(machine, service):
            return machine.succeed(f"systemctl show {service} -p InvocationID --value").strip()

        start_all()
        with subtest("standalone and nested migrations share one PostgreSQL history"):
            alpha.wait_for_unit("schema.service")
            beta.wait_for_unit("shop-migrate.service")
            beta.wait_for_unit("shop.service")
            assert history() == "1"
            beta.wait_until_succeeds(client("shop", "INSERT INTO entries VALUES (1)"), timeout=90)
            beta.fail(client("shop", "DELETE FROM history"), client("shop", "DROP TABLE entries"))
            alpha.wait_for_unit("local.service")
            assert alpha.succeed("${lib.getExe pkgs.sqlite} /var/lib/local/data.sqlite 'SELECT count(*) FROM local'").strip() == "0"

        updated = "/run/booted-system/specialisation/updated/bin/switch-to-configuration test"
        with subtest("a rolling deployment starts the new application after migrating"):
            first = invocation(beta, "shop")
            beta.succeed(updated)
            beta.wait_until_succeeds("idr-mesh status | jq -e '.workloads.shop.rollout.current'", timeout=90)
            running = invocation(beta, "shop")
            assert running and running != first and history() == "1,2"
            beta.succeed("grep -zFxq SHOP_RELEASE=2 /proc/$(systemctl show -p MainPID --value shop)/environ")
            beta.succeed("test $(systemctl show shop -p ExecMainStartTimestampMonotonic --value) -ge $(systemctl show shop-migrate -p ActiveEnterTimestampMonotonic --value)")
            assert entries() == "1|10"

        with subtest("a new directory changes only the affected database, despite a conflicting session"):
            local = invocation(alpha, "local")
            initial = invocation(alpha, "schema")
            alpha.execute("idr-postgresql orders -XAtq -d shop < ${competitor} >&2 &")
            alpha.wait_until_succeeds("idr-postgresql orders -XAtq -c 'SELECT wait_event FROM pg_stat_activity' | grep -x PgSleep", timeout=30)
            alpha.succeed(updated)
            migrated = invocation(alpha, "schema")
            assert migrated and initial != migrated and history() == "1,2,3"
            alpha.succeed("journalctl -b -u schema -o cat | grep 'SQLSTATE 40001'")
            assert query(alpha, "SELECT id, amount FROM entries", "shop") == "1|11"
            alpha.succeed(updated)
            assert invocation(alpha, "schema") == migrated and invocation(alpha, "local") == local

        with subtest("failed SQL blocks new starts and leaves the running replica serving"):
            beta.fail("/run/booted-system/specialisation/broken/bin/switch-to-configuration test")
            assert invocation(beta, "shop") == running
            assert entries() == "1|11"
            beta.succeed("systemctl stop shop", "systemctl start shop")
            beta.fail("systemctl is-active shop")
            # Not in auto-restart.
            beta.succeed("systemctl is-failed shop-migrate")
            assert beta.succeed("journalctl -b -u shop-migrate -o cat").count("division by zero") == 1
            assert history() == "1,2,3"

        with subtest("correcting just the migrations starts the blocked release"):
            beta.succeed(updated)
            beta.wait_for_unit("shop.service")
            assert entries() == "1|11"

        with subtest("a rollback without the database ends, and recovers once it returns"):
            alpha.succeed("systemctl stop orders")
            beta.wait_until_succeeds("idr-mesh status | jq -e '.workloads.shop.ready | not'", timeout=60)
            # The second one finds systemd between its attempts.
            for _ in range(2):
                assert beta.execute("timeout 90 /run/booted-system/bin/switch-to-configuration test >&2")[0] == 4
            beta.fail("systemctl is-active shop")
            alpha.succeed("systemctl start orders")
            beta.wait_until_succeeds("systemctl is-active shop", timeout=180)
            # The newer schema stays.
            assert entries() == "1|11"
            assert history() == "1,2,3"
      '';
    });
  };
}
