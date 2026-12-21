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
      release = {
        systemd.service.environment.SHOP_RELEASE = "2";
        services.migrate.idr.goose.migrationsDirs = [amount];
      };
    in {
      imports = [(lib.modules.importApply ../../postgresql/checks/fixture.nix {inherit top;})];
      name = "goose";

      nodes.alpha = {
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
            inbound = [
              {
                proto = "tcp";
                port = 5432;
              }
            ];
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
        specialisation.updated.configuration.system.services.schema.idr.goose.migrationsDirs = [amount];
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
          migrate = "${config.services.migrate.systemd.unitName}.service";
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
            idr.postgresql-client.migrator.pgbouncer = {
              enable = true;
              # A session lock must never go through this transaction pool.
              settings.databases."*" = "host=127.0.0.1 port=1";
            };
          };
          systemd.service = {
            after = [migrate];
            serviceConfig.ExecCondition = "${pkgs.pkgsLinux.systemd}/bin/systemctl is-active --quiet ${migrate}";
          };
        };
        specialisation.updated.configuration.system.services.shop = release;
        specialisation.broken.configuration.system.services.shop = {
          imports = [release];
          services.migrate.idr.goose.migrationsDirs = [
            (pkgs.writeTextDir "003_broken.sql" ''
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

        def invocation(machine, service):
            return machine.succeed(f"systemctl show {service} -p InvocationID --value").strip()

        start_all()
        with subtest("standalone and nested migrations share one PostgreSQL history"):
            alpha.wait_for_unit("schema.service")
            beta.wait_for_unit("shop-migrate.service")
            beta.wait_for_unit("shop.service")
            assert history() == "1"
            beta.wait_until_succeeds(client("shop", "INSERT INTO entries VALUES (1)"), timeout=30)
            beta.fail(client("shop", "DELETE FROM history"), client("shop", "DROP TABLE entries"))
            alpha.wait_for_unit("local.service")
            assert alpha.succeed("${lib.getExe pkgs.sqlite} /var/lib/local/data.sqlite 'SELECT count(*) FROM local'").strip() == "0"

        updated = "/run/booted-system/specialisation/updated/bin/switch-to-configuration test"
        with subtest("a rolling deployment starts the new application after migrating"):
            first = invocation(beta, "shop")
            beta.succeed(updated)
            beta.wait_until_succeeds("idr-mesh status | jq -e '.workloads.shop.rollout.current'", timeout=60)
            running = invocation(beta, "shop")
            assert running and running != first and history() == "1,2"
            beta.succeed("grep -zFxq SHOP_RELEASE=2 /proc/$(systemctl show -p MainPID --value shop)/environ")
            beta.succeed("test $(systemctl show shop -p ExecMainStartTimestampMonotonic --value) -ge $(systemctl show shop-migrate -p ActiveEnterTimestampMonotonic --value)")
            assert beta.succeed(client("shop", "SELECT id, amount FROM entries")).strip() == "1|10"

        with subtest("a new directory changes only the affected database"):
            local = invocation(alpha, "local")
            initial = invocation(alpha, "schema")
            alpha.succeed(updated)
            migrated = invocation(alpha, "schema")
            assert migrated and initial != migrated and history() == "1,2"
            alpha.succeed(updated)
            assert invocation(alpha, "schema") == migrated and invocation(alpha, "local") == local

        with subtest("failed SQL blocks new starts and leaves the running replica serving"):
            beta.fail("/run/booted-system/specialisation/broken/bin/switch-to-configuration test")
            beta.succeed("systemctl is-failed shop-migrate")
            assert invocation(beta, "shop") == running
            assert beta.succeed(client("shop", "SELECT id, amount FROM entries")).strip() == "1|10"
            beta.succeed("systemctl stop shop", "systemctl start shop")
            beta.fail("systemctl is-active shop")
            assert beta.succeed("journalctl -b -u shop-migrate -o cat").count("division by zero") == 1
            assert history() == "1,2"

        with subtest("correcting just the migrations starts the blocked release"):
            beta.succeed(updated)
            beta.wait_for_unit("shop.service")
            assert beta.succeed(client("shop", "SELECT id, amount FROM entries")).strip() == "1|10"

        with subtest("rollback preserves the newer schema"):
            beta.succeed("/run/booted-system/bin/switch-to-configuration test")
            beta.wait_for_unit("shop.service")
            assert beta.succeed(client("shop", "SELECT id, amount FROM entries")).strip() == "1|10"
            assert history() == "1,2"
      '';
    });
  };
}
