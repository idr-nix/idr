top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.mariadb = pkgs.testers.runNixOSTest ({
      meshFixture,
      nodes,
      ...
    }: let
      secret = value: {exec = "printf %s ${lib.escapeShellArg value}";};
      psk = secret meshFixture.psk;
      shopId = "ad0000000002";
      migrationId = "ad0000000003";
      privileges = ["CREATE" "INSERT" "SELECT"];
      services = nodes.alpha.system.services;
      prepared = services.ledger.idr.mariadb.clients.editor.logins.editor-b.password;
      endpoints =
        lib.genAttrs ["shop" "editor"] (name:
          lib.getAttrs ["host" "port"] services.${name}.idr.mariadb-client.${name});
    in {
      imports = [
        (lib.modules.importApply ../../mesh/checks/fixture.nix {
          inherit top;
          gamma = true;
        })
      ];
      name = "mariadb";
      defaults.system.services.orders = {
        imports = [top.self.modules.service.mariadb];
        idr.mesh.id = "ad0000000001";
        idr.dataDirs.default.path = "/srv/orders";
        idr.mariadb = {
          galera = {
            enable = true;
            inherit psk;
          };
          clients.shop = {
            meshId = shopId;
            inherit psk;
            password = secret "public-test-shop";
            databases.shop_orders = {inherit privileges;};
          };
          clients.schema = {
            meshId = migrationId;
            inherit psk;
            password = secret "public-test-schema";
            databases.shop_orders.privileges = privileges ++ ["UPDATE"];
          };
        };
      };
      nodes.alpha = machine: {
        imports = [(lib.modules.importApply ../../telemetry/checks/collector.nix {inherit top;})];
        # alpha also runs etcd and the private database.
        virtualisation.memorySize = lib.mkForce 2048;
        idr.network.namespaces.ledger = {};
        system.services.schema = {
          imports = [
            top.self.modules.service.goose
            machine.config.system.services.orders.idr.mariadb.clients.schema.module
          ];
          idr.mesh.id = migrationId;
          idr.goose.migrationsDirs = [
            (pkgs.writeTextDir "001_items.sql" ''
              -- +goose Up
              CREATE TABLE items (id INT PRIMARY KEY);
              INSERT INTO items VALUES (@@session.wsrep_sync_wait);
            '')
          ];
        };
        system.services.shop = {config, ...}: {
          imports = [machine.config.system.services.orders.idr.mariadb.clients.shop.module];
          idr.mesh.id = shopId;
          process.argv = ["${pkgs.pkgsLinux.coreutils}/bin/sleep" "infinity"];
          systemd.service.serviceConfig = {
            DynamicUser = true;
            LoadCredential = "password:${config.idr.mariadb-client.shop.passwordFile}";
          };
        };
        system.services.ledger = {config, ...}: {
          imports = [top.self.modules.service.mariadb];
          idr.network.join = "ledger";
          idr.dataDirs.default.path = "/srv/ledger";
          idr.mariadb.port = 3307;
          idr.secrets.editor = {
            sopsFile = ../../testing/fixtures/runtime-secrets/generated.enc.json;
            format = "json";
            key = "password";
            generate.password = {};
          };
          idr.mariadb.clients.editor = {
            rotation.names = ["editor" "editor-b" "editor-c"];
            password = config.idr.secrets.editor;
            databases.ledger.privileges = privileges ++ ["UPDATE"];
          };
        };
        system.services.migrate = {
          imports = [
            top.self.modules.service.goose
            machine.config.system.services.ledger.idr.mariadb.clients.editor.module
          ];
          idr.network.join = "ledger";
          idr.goose.migrationsDirs = [
            (pkgs.writeTextDir "001_items.sql" ''
              -- +goose Up
              CREATE TABLE items (id INT PRIMARY KEY);
              INSERT INTO items SELECT 1 FROM goose_lock WHERE locked AND SUBSTRING_INDEX(CURRENT_USER(), '@', 1) = 'editor';
            '')
          ];
        };
        system.services.editor = {config, ...}: let
          load = "${pkgs.pkgsLinux.coreutils}/bin/cp --remove-destination ${config.idr.mariadb-client.editor.credentials.path} /run/editor/login";
        in {
          imports = [machine.config.system.services.ledger.idr.mariadb.clients.editor.module];
          idr.network.join = "ledger";
          idr.mariadb-client.editor.onChange = "reload";
          process.argv = ["${pkgs.pkgsLinux.coreutils}/bin/sleep" "infinity"];
          systemd.service.serviceConfig = {
            DynamicUser = true;
            RuntimeDirectory = "editor";
            RuntimeDirectoryMode = "0700";
            ExecStartPre = [load];
            ExecReload = [load];
          };
        };
        # MariaDB 11.4 cannot run past January 2038, and clients refuse its
        # generated certificate after ten years. This copy of the shared
        # promoted fixture expires in 2035, before both.
        specialisation.rotated.configuration.system.services = {
          ledger.idr.secrets.editor.sopsFile = lib.mkForce ./fixtures/promoted.enc.json;
          migrate = {
            # Hold the new migration until MariaDB refuses the outgoing login.
            systemd.service.unitConfig.ConditionPathExists = "/run/advance-schema";
            idr.goose.migrationsDirs = [
              (pkgs.writeTextDir "002_more.sql" ''
                -- +goose Up
                INSERT INTO items SELECT 5 FROM goose_lock WHERE locked AND SUBSTRING_INDEX(CURRENT_USER(), '@', 1) = 'editor-b';
              '')
            ];
          };
        };
      };

      testScript = ''
        ${meshFixture.script}
        import shlex

        client = "${lib.getExe' pkgs.pkgsLinux.mariadb "mariadb"}"
        endpoints = json.loads('${builtins.toJSON endpoints}')
        tables = {"shop": "shop_orders.items", "editor": "ledger.items"}
        logins = "/run/mariadb-check-logins"

        # The shell builtin printf keeps the password out of every argument list.
        def save_login(name, user, password_command):
            alpha.succeed(
                f"umask 077; mkdir -p {logins}; "
                f"printf '[client]\\nuser=%s\\npassword=%s\\n' {user} \"$({password_command})\" > {logins}/{name}"
            )

        def query(app, login, statement):
            endpoint = endpoints[app]
            return inside(
                f"{client} --defaults-file={logins}/{login} --protocol=tcp --connect-timeout=4 "
                f"--host={endpoint['host']} --port={endpoint['port']} -Ne {shlex.quote(statement)}",
                app,
            )

        # A retry after a lost reply finds its row already written.
        def add(app, login, number):
            statement = f"INSERT IGNORE INTO {tables[app]} VALUES ({number})"
            alpha.wait_until_succeeds(query(app, login, statement), timeout=60)

        def rows(app):
            return f"SELECT GROUP_CONCAT(id ORDER BY id) FROM {tables[app]}"

        def denied(app, login, statement="SELECT 1", code=1045):
            output = alpha.fail(query(app, login, statement) + " 2>&1")
            assert f"ERROR {code}" in output, output

        def wait_local(machine, statement, expected):
            machine.wait_until_succeeds(
                f"{client} --no-defaults --user=root --socket=${services.orders.idr.mariadb.socket} "
                f"-Ne {shlex.quote(statement)} | grep -Fx {shlex.quote(expected)}",
                timeout=120,
            )

        def wait_synced(machine, count):
            wait_local(
                machine,
                "SELECT COUNT(*) FROM information_schema.GLOBAL_STATUS WHERE (VARIABLE_NAME, VARIABLE_VALUE) IN "
                f"(('WSREP_CLUSTER_SIZE', '{count}'), ('WSREP_CLUSTER_STATUS', 'Primary'), "
                "('WSREP_LOCAL_STATE_COMMENT', 'Synced'), ('WSREP_READY', 'ON'))",
                "4",
            )

        with subtest("two copies form one cluster that serves the shop and denies other access"):
            alpha.start()
            beta.start()
            alpha.wait_for_unit("idr-etcd-rbac-main.service")
            wait_synced(alpha, 2)
            wait_synced(beta, 2)
            alpha.wait_for_unit("shop.service")
            save_login("shop", "shop", inside("cat /run/credentials/shop.service/password", "shop"))
            save_login("wrong", "shop", "echo public-test-wrong")
            alpha.wait_for_unit("schema.service")
            alpha.wait_until_succeeds(query("shop", "shop", rows("shop")) + " | grep -Fx 1", timeout=60)
            denied("shop", "wrong")
            denied("shop", "shop", "DELETE FROM shop_orders.items", 1142)
            # An unescaped underscore in the grant would match this name too.
            denied("shop", "shop", "CREATE DATABASE shopxorders", 1044)
            alpha.wait_until_succeeds(
                inside("curl -fsS --max-time 3 http://127.0.0.1:9104/metrics", "orders") + " | grep -Ecx 'mysql_up 1|mysql_global_status_wsrep_cluster_size 2' | grep -Fx 2",
                timeout=45,
            )

        with subtest("a third copy joins with the existing data"):
            gamma.start()
            for machine in members.values():
                wait_synced(machine, 3)
            wait_local(gamma, rows("shop"), "1")
            add("shop", "shop", 2)

        with subtest("writes continue without a member and it returns to the same data"):
            identity = "jq -er .state /srv/orders/instance-name.json"
            kept = beta.succeed(identity)
            beta.succeed("sync")
            beta.crash()
            wait_synced(alpha, 2)
            wait_synced(gamma, 2)
            alpha.succeed("systemctl restart schema")
            add("shop", "shop", 3)
            beta.start()
            for machine in members.values():
                wait_synced(machine, 3)
                wait_local(machine, rows("shop"), "1,2,3")
            assert beta.succeed(identity) == kept
            alpha.wait_until_succeeds(query("shop", "shop", rows("shop")) + " | grep -Fx 1,2,3", timeout=45)

        with subtest("a private database serves its namespace without the mesh or a public port"):
            alpha.wait_for_unit("editor.service")
            loaded = inside("cat /run/editor/login", "editor")
            save_login("initial", "editor", loaded + " | jq -r .password")
            alpha.wait_for_unit("migrate.service")
            assert alpha.succeed(query("editor", "initial", rows("editor"))).strip() == "1"
            security = alpha.succeed("systemd-analyze security --no-pager --threshold=15 migrate.service")
            print(security.splitlines()[-1])
            alpha.fail("test -e /run/idr-mesh-agent/registered/ledger")
            outside = f"{client} --no-defaults --protocol=tcp --connect-timeout=4 --host=192.168.1.1 --port={endpoints['editor']['port']} -e 'SELECT 1' 2>&1"
            # Without a route to alpha, the refusal would prove nothing.
            beta.wait_until_succeeds("ping -c 1 -W 2 192.168.1.1", timeout=30)
            assert "Can't connect" in beta.fail(outside)

        with subtest("the prepared login works before promotion and the old login works after it"):
            save_login("prepared", "editor-b", "cat ${prepared.path}")
            save_login("mixed", "editor", "cat ${prepared.path}")
            add("editor", "prepared", 2)
            denied("editor", "mixed")
            invocation = "systemctl show ledger editor -P InvocationID"
            before = alpha.succeed(invocation)
            alpha.succeed("/run/booted-system/specialisation/rotated/bin/switch-to-configuration test", timeout=90)
            alpha.wait_until_succeeds(loaded + """ | jq -e '.user == "editor-b"'""", timeout=45)
            save_login("promoted", "editor-b", loaded + " | jq -r .password")
            alpha.succeed(f"cmp {logins}/prepared {logins}/promoted")
            add("editor", "promoted", 3)
            add("editor", "initial", 4)
            assert alpha.succeed(invocation) == before

        with subtest("expiry revokes only the old login and keeps the data"):
            alpha.wait_for_unit("idr-secrets-expire.service")
            deadline = json.loads(alpha.succeed("cat /run/idr-secrets-expiry.json"))["state"]
            alpha.succeed(query("editor", "initial", "SELECT 1"), f"date -s @{deadline // 10**9 + 2}")
            # MariaDB reports the lock only to a login with the correct password.
            refused = alpha.wait_until_fails(query("editor", "initial", "SELECT 1") + " 2>&1", timeout=45)
            assert "ERROR 4151" in refused, refused
            denied("editor", "mixed")
            assert alpha.succeed(query("editor", "promoted", rows("editor"))).strip() == "1,2,3,4"
            assert alpha.succeed(invocation) == before

        with subtest("Goose continues the same history with the promoted login"):
            alpha.succeed("touch /run/advance-schema", "systemctl start migrate")
            assert alpha.succeed(query("editor", "promoted", rows("editor"))).strip() == "1,2,3,4,5"
      '';
    });
  };
}
