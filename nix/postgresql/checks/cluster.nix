# The cluster `orders` with a member on alpha and on beta. alpha's shop
# and the two replicas of billing connect with libpq's environment alone,
# through Envoy in their workloads, billing's through PgBouncer in front of
# it, which follows a failover too; beta's other reaches the port without
# being a client and is refused. Settings apply without a restart, and those
# that need one when restarted; a new package restarts the members by turns,
# and new ports of Envoy and PgBouncer the replicas with them; a crashed
# primary fails over without losing an acknowledged commit and rejoins; a
# removed client loses its login.
top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.postgresql-cluster = pkgs.testers.runNixOSTest ({
      postgresqlFixture,
      meshFixture,
      nodes,
      ...
    }: let
      inherit (postgresqlFixture) psk client orders storeId storePort;
      dbId = "666666666666";
      shopId = "777777777777";
      billingId = "888888888888";
      otherId = "999999999999";
      member = {config, ...}: {
        imports = [(lib.modules.importApply ../../telemetry/checks/collector.nix {inherit top;})];
        options.test.shopRemoved = lib.mkEnableOption "the removal of the client shop";
        config = {
          system.services.orders = {
            imports = [orders];
            idr.postgresql = {
              exporter.enable = true;
              # After the standby changes address, its old TCP connection
              # holds the replication slot until the sender times out.
              settings.wal_sender_timeout = "15s";
              settings.wal_receiver_status_interval = "3s";
              clients.shop = lib.mkIf (!config.test.shopRemoved) {
                meshId = shopId;
                inherit psk;
              };
              clients.billing = {
                meshId = billingId;
                inherit psk;
              };
              roles.billing.memberOf = ["pg_read_all_data"];
              databases.postgres.sql = ''
                GRANT CONNECT ON DATABASE postgres TO rewind;
                REVOKE CONNECT ON DATABASE postgres FROM PUBLIC;
              '';
              databases.shop = lib.mkIf (!config.test.shopRemoved) {
                extensions = ["pgcrypto"];
                sql = "CREATE SCHEMA IF NOT EXISTS billing AUTHORIZATION billing;";
              };
            };
            # A peer that reaches the port, but is no client.
            idr.mesh.peers.${otherId} = {
              inherit psk;
              inbound.postgresql = {
                proto = "tcp";
                port = 5432;
              };
            };
          };
          system.services.billing = {config, ...}: {
            imports = [top.self.modules.service.mesh nodes.alpha.system.services.orders.idr.postgresql.clients.billing.module client];
            idr.mesh = {
              id = billingId;
              rolling.enable = true;
              healthChecks.database.exec = [(lib.getExe' pkgs.postgresql_18 "psql") "-c" "SELECT 1"];
            };
            idr.postgresql-client.billing.pgbouncer = {
              enable = true;
              exporter.enable = true;
              settings.pgbouncer.stats_users = "billing";
              # Saturate a pool of its own without blocking the health check.
              settings.databases.queued = "host=127.0.0.1 port=${toString config.idr.postgresql-client.billing.port} dbname=billing pool_size=1";
            };
          };
          specialisation = let
            settings = {
              work_mem = "16MB";
              max_connections = 120;
            };
            upgrade = {config, ...}: {
              system.services.orders.idr.postgresql = {
                package = pkgs.postgresql_18.withPackages (ps: [ps.pgvector]);
                databases = lib.mkIf (!config.test.shopRemoved) {shop.extensions = ["vector"];};
                inherit settings;
              };
              system.services.billing.idr.postgresql-client.billing = {
                port = 5440;
                pgbouncer.settings.pgbouncer.listen_port = 6433;
              };
            };
          in {
            settings.configuration = {
              system.services.orders.idr.postgresql.settings =
                settings
                // {
                  archive_command = "cp %p /var/lib/postgresql-orders/archived-%f";
                  archive_mode = "always";
                };
              system.services.billing.idr.postgresql-client.billing.pgbouncer.settings.pgbouncer.default_pool_size = 10;
              networking.hosts."127.0.0.99" = ["new-host.example.test"];
            };
            upgrade.configuration = upgrade;
            removed.configuration = {
              imports = [upgrade];
              test.shopRemoved = true;
              system.services.orders.idr.postgresql.exporter.enable = lib.mkForce false;
            };
          };
        };
      };
    in {
      imports = [(lib.modules.importApply ./fixture.nix {inherit top;})];
      name = "postgresql-cluster";

      nodes = {
        alpha = {
          imports = [member];
          system.services.shop = {
            imports = [top.self.modules.service.mesh nodes.alpha.system.services.orders.idr.postgresql.clients.shop.module client];
            idr.mesh.id = shopId;
            idr.postgresql-client.shop.replicas.enable = true;
          };
        };
        beta = {
          imports = [member];
          system.services.other = {
            imports = [top.self.modules.service.mesh client];
            idr.mesh.id = otherId;
            idr.mesh.peers.${dbId}.psk = psk;
          };
        };
      };

      testScript = assert nodes.alpha.system.services.orders.idr.mesh.peers.${storeId}.dependency; ''
        ${meshFixture.script}
        ${postgresqlFixture.script}

        def view():
            for machine in members.values():
                try:
                    return patroni(machine)["members"]
                except Exception:
                    pass
            return []

        def leader():
            return next(by_name[m["name"]] for m in view() if m["role"] == "leader")

        def settled():
            ms = view()
            return sorted(m["role"] for m in ms) == ["leader", "sync_standby"] and all(m["state"] in ("running", "streaming") for m in ms)

        def wait_settled(timeout=180):
            with alpha.nested("waiting for a leader and a streaming synchronous replica"):
                retry(lambda _: settled(), timeout)

        def switch(name):
            for machine in members.values():
                machine.succeed(f"systemd-run --no-block --unit=switch-{name} --property=Type=oneshot --remain-after-exit "
                                f"/run/booted-system/specialisation/{name}/bin/switch-to-configuration test")
            for machine in members.values():
                machine.wait_for_unit(f"switch-{name}.service", timeout=300)

        # When the unit left the state active and entered it again, in microseconds.
        def restarted(machine, unit):
            return [
                int(machine.succeed(f"date -d \"$(systemctl show {unit} -P {edge}Timestamp --timestamp=us+utc)\" +%s%6N"))
                for edge in ("ActiveExit", "ActiveEnter")
            ]

        def started():
            return {name: query(machine, "SELECT pg_postmaster_start_time()") for name, machine in members.items()}

        def wait_ready():
            for machine in members.values():
                machine.wait_until_succeeds("jq -e .ready /run/idr-mesh-readiness/orders/status.json", timeout=60)

        # A deployment finishes although the member cannot be ready yet.
        def deployed_while_waiting(machine):
            machine.wait_for_unit("orders.service", timeout=120)
            machine.wait_for_unit("multi-user.target", timeout=60)
            machine.succeed("/run/current-system/bin/switch-to-configuration test", timeout=60)
            machine.succeed("test $(systemctl show orders -P SubState) = running")
            machine.succeed("jq -e '.ready == false' /run/idr-mesh-readiness/orders/status.json")

        with subtest("a member waits for its etcd store outside the deployment"):
            alpha.start()
            alpha.wait_for_unit("orders-store.service")
            # Patroni already leads during its first bootstrap, which it does
            # not resume after losing etcd.
            alpha.wait_until_succeeds("jq -e .ready /run/idr-mesh-readiness/orders/status.json", timeout=180)
            # Wait for the primary to revoke public access before testing the exporter.
            alpha.wait_until_succeeds("""idr-postgresql orders -XAtq -c "SELECT has_database_privilege('pg_monitor', 'postgres', 'CONNECT')" | grep -Fx f""", timeout=60)
            alpha.succeed("systemctl stop orders-store.service")
            beta.start()
            deployed_while_waiting(beta)
            # A reload leaves the waiting member running.
            invocation = beta.succeed("systemctl show orders -P InvocationID")
            beta.succeed("systemctl reload orders.service")
            alpha.succeed("systemctl start orders-store.service")
        wait_settled()
        wait_ready()
        assert beta.succeed("systemctl show orders -P InvocationID") == invocation

        def reader(recovery):
            command = client("shop") + " -p 5433 -c 'SELECT pg_is_in_recovery(), count(*) >= 1 FROM entries'"
            check = f"{command} | grep -Fx '{recovery}|t'"
            alpha.wait_until_succeeds(check, timeout=45)
            # A two-member cluster has one eligible reader. Once healthy,
            # the primary should receive no fraction of the reader traffic.
            if recovery == "t":
                alpha.succeed(f"for i in $(seq 1 12); do {check} || exit 1; done")

        def scrape(pattern):
            address = "${nodes.alpha.system.services.telemetry-collector.idr.telemetry.collector.inventory.sources.orders.metrics.patroni.address}"
            return inside(f"curl -fsS http://{address}/metrics | grep -q '{pattern}'", "telemetry-collector")

        exporter = inside("curl -fsS --max-time 10 http://${nodes.alpha.system.services.telemetry-collector.idr.telemetry.collector.inventory.sources.orders.metrics.exporter.address}/metrics", "telemetry-collector")

        with subtest("the members form one cluster in etcd"):
            names = {machine: json.loads(machine.succeed("cat /var/lib/idr-mesh-names/orders.json"))["state"] for machine in members.values()}
            by_name = {name: machine for machine, name in names.items()}
            assert len(by_name) == 2 and set(by_name) == {m["name"] for m in view()}
            key = f"/idr/postgresql/{mesh_prefix}/${dbId}/leader"
            read = f"etcdctl --endpoints=http://${storeId}.mesh:${toString storePort} get {key} --print-value-only"
            assert beta.succeed(inside(read, "orders")).strip() == names[leader()]
            assert not alpha.succeed(admin + f"get {key} --print-value-only").strip()
            for machine in members.values():
                assert machine.succeed("systemctl show orders.service -p NRestarts --value").strip() == "0"
                machine.wait_for_unit("telemetry-collector.service")
                machine.wait_until_succeeds(scrape("^patroni_primary"), timeout=60)
                machine.wait_until_succeeds("grep -q '^idr_postgresql_apply_failing 0' /run/idr-telemetry/files/orders/postgresql.prom", timeout=60)

        with subtest("each exporter monitors its local member without a password or superuser rights"):
            for machine in members.values():
                # Open a fresh connection after the revocation, even if the collector already scraped.
                machine.succeed("systemctl restart orders-exporter")
                machine.wait_until_succeeds(f"{exporter} > /tmp/orders.prom && grep -Fx 'pg_up 1' /tmp/orders.prom", timeout=60)
                machine.succeed("grep -Fx 'pg_exporter_last_scrape_error 0' /tmp/orders.prom")
                machine.fail("grep -F 'query=\"' /tmp/orders.prom")
                assert machine.succeed("systemctl show orders-exporter -P DynamicUser").strip() == "yes"
                security = machine.succeed("systemd-analyze security --no-pager --threshold=15 orders-exporter.service")
                print(security.splitlines()[-1])
                assert query(machine, "SELECT pg_has_role(r.oid, 'pg_monitor', 'MEMBER'), r.rolsuper, "
                             "r.rolpassword IS NULL, a.client_addr IS NULL FROM pg_stat_activity a "
                             "JOIN pg_authid r ON r.oid = a.usesysid WHERE a.application_name = 'idr-postgres-exporter' LIMIT 1") == "t|f|t|t"
            monitor = query(alpha, "SELECT usename FROM pg_stat_activity WHERE application_name = 'idr-postgres-exporter' LIMIT 1")

        with subtest("clients connect by their mesh identity, and nothing else does"):
            for service in ("shop", "billing"):
                alpha.succeed(f"systemctl start {service}.service")
            alpha.wait_until_succeeds(client("shop", "CREATE TABLE entries (id int PRIMARY KEY)"), timeout=90)
            primary = leader()
            commits = exporter + """ | awk '/^pg_stat_database_xact_commit[{].*datname="shop"/ {print $2}'"""
            previous = float(primary.succeed(commits))
            alpha.succeed(client("shop", "INSERT INTO entries VALUES (0)"))
            retry(lambda _: float(primary.succeed(commits)) > previous, timeout_seconds=15)
            assert alpha.succeed(client("shop", "SELECT current_user, current_database(), count(*) FROM entries")).strip() == "shop|shop|1"
            alpha.wait_until_succeeds(client("billing", "CREATE TABLE invoices (id int)"), timeout=60)
            assert alpha.succeed(client("billing", "SELECT current_user, current_database()")).strip() == "billing|billing"
            beta.succeed("systemctl start other.service")
            refused = inside("env PGHOST=${dbId}.mesh PGUSER=shop PGDATABASE=shop PGCONNECT_TIMEOUT=5 psql -XAtq -c 'SELECT 1' 2>&1", "other")
            beta.wait_until_succeeds(f"({refused} || true) | grep 'no pg_hba.conf entry'", timeout=60)
            assert query(primary, "SELECT extname FROM pg_extension WHERE extname = 'pgcrypto'", database="shop") == "pgcrypto"
            assert query(primary, "SELECT nspowner::regrole FROM pg_namespace WHERE nspname = 'billing'", database="shop") == "billing"
            assert query(primary, "SELECT pg_has_role('billing', 'pg_read_all_data', 'MEMBER')") == "t"
            assert query(primary, "SELECT pg_get_userbyid(datdba) FROM pg_database WHERE datname = 'shop'") == "shop"

        pool_exporter = inside("curl -fsS --max-time 5 http://${nodes.alpha.system.services.telemetry-collector.idr.telemetry.collector.inventory.sources.billing.metrics.pgbouncer-billing.address}/metrics", "telemetry-collector")
        with subtest("the application's exporter sees its PgBouncer queue grow and clear"):
            alpha.wait_until_succeeds(pool_exporter + " | grep -Fx 'pgbouncer_up 1'", timeout=30)
            security = alpha.succeed("systemd-analyze security --no-pager --threshold=15 billing-exporter-pgbouncer-billing.service")
            print(security.splitlines()[-1])
            stats = client("billing") + " -U idr_stats_${top.idr-lib.shortHash 12 "billing"}"
            alpha.succeed(stats + " -d pgbouncer -c 'SHOW STATS'")
            alpha.fail(stats + " -d pgbouncer -c RELOAD", stats + " -d billing -c 'SELECT 1'")
            queued = client("billing") + " -d queued -c "
            sleeper = " FROM pg_stat_activity WHERE datname='billing' AND state='active' AND query='SELECT pg_sleep(60)'"
            alpha.succeed(f"({queued}'SELECT pg_sleep(60)' >/dev/null 2>&1 &)")
            retry(lambda _: query(primary, "SELECT count(*)" + sleeper) == "1", timeout_seconds=15)
            def wait_count(waiting):
                maxwait = "[1-9][0-9]*" if waiting else "0"
                return f"{pool_exporter} >/tmp/pool.prom && " + " && ".join(
                    f"""grep -E '^pgbouncer_pools_client_{metric}[{{].*database="queued".*[}}] {value}$' /tmp/pool.prom"""
                    for metric, value in [("waiting_connections", waiting), ("maxwait_seconds", maxwait)]
                )
            try:
                alpha.succeed(f"({queued}'SELECT 42' >/tmp/waited 2>&1 &)")
                alpha.wait_until_succeeds(wait_count(1), timeout=15)
            finally:
                query(primary, "SELECT pg_cancel_backend(pid)" + sleeper)
            alpha.wait_until_succeeds("grep -Fx 42 /tmp/waited", timeout=15)
            alpha.wait_until_succeeds(wait_count(0), timeout=15)

        with subtest("a client's Envoy soon repeats a failed first check of the primary"):
            nft = "ip netns exec idr-mesh-shop nft"
            alpha.succeed(
                f"{nft} 'add table inet block; add chain inet block out {{ type filter hook output priority -300; }}; add rule inet block out tcp dport ${toString (import ../api-port.nix)} drop'",
                "systemctl restart shop-postgresql-shop.service",
                f"sleep 3; {nft} delete table inet block",
            )
            alpha.wait_until_succeeds(client("shop", "SELECT 1"), timeout=15)

        with subtest("a lagging standby leaves the read pool and catches up"):
            reader("t")
            standby = next(m for m in members.values() if m != leader())
            # Patroni resumes pg_wal_replay_pause(). Stop only the replay
            # process so the standby keeps receiving and acknowledging WAL.
            startup = query(standby, "SELECT pid FROM pg_stat_activity WHERE backend_type = 'startup'")
            standby.succeed(f"kill -STOP {startup}")
            try:
                alpha.succeed(client("shop", "CREATE TABLE lag AS SELECT md5(i::text) FROM generate_series(1,500000) i"))
                assert int(query(standby, "SELECT pg_last_wal_receive_lsn() - pg_last_wal_replay_lsn()")) > 16 * 1024**2
                reader("f")
            finally:
                standby.succeed(f"kill -CONT {startup}")
            reader("t")

        with subtest("settings apply without a restart, and wait for one where PostgreSQL needs it"):
            before = started()
            primary = leader()
            query(primary, "COMMENT ON ROLE billing IS 'accounts'; GRANT pg_monitor TO billing")
            pool = alpha.succeed("systemctl show billing-pgbouncer-billing -P InvocationID")
            switch("settings")
            # PgBouncer has reloaded, so that the application's next start keeps it.
            alpha.succeed(client("billing") + " -d pgbouncer -c 'SHOW CONFIG' | grep '^default_pool_size|10|'", "systemctl restart billing")
            assert alpha.succeed("systemctl show billing-pgbouncer-billing -P InvocationID") == pool
            for machine in members.values():
                machine.succeed("grep new-host.example.test /etc/hosts")
                machine.succeed(inside("getent --no-addrconfig ahostsv6 ${storeId}.mesh | grep -F 'fdb4:cb46:ef1:'", "orders"))
                machine.wait_until_succeeds("test \"$(idr-postgresql orders -XAtq -c 'SHOW work_mem')\" = 16MB", timeout=60)
                machine.wait_until_succeeds(scrape("^patroni_pending_restart.* 1$"), timeout=60)
            assert started() == before
            assert query(primary, "SHOW archive_mode") == "on"
            query(primary, "SELECT pg_create_restore_point('after-settings')")
            segment = query(primary, "SELECT pg_walfile_name(pg_switch_wal())")
            primary.wait_until_succeeds(f"cd /var/lib/postgresql-orders && cmp pgdata/pg_wal/{segment} archived-{segment}", timeout=60)
            # The local scrape can see the flag before the next heartbeat
            # publishes it to etcd, where patronictl selects the members.
            retry(lambda _: {m["name"] for m in view() if m.get("pending_restart")} == set(by_name), timeout_seconds=60)
            alpha.succeed("idr-postgresql orders patronictl restart ${dbId} --pending --force")
            for machine in members.values():
                machine.wait_until_succeeds("test \"$(idr-postgresql orders -XAtq -c 'SHOW max_connections')\" = 120", timeout=90)
                assert query(machine, "SHOW archive_mode") == "always"

        with subtest("a new package restarts the members by turns while the shop writes"):
            writer = "\n".join([
                "i=2",
                "while [ ! -e /tmp/stop ]; do",
                f"  if {client('shop')} -c \"INSERT INTO entries VALUES ($i)\" >/dev/null 2>&1; then echo $i >> /tmp/acknowledged; fi",
                "  i=$((i+1))",
                "  sleep 0.2",
                "done",
            ])
            alpha.succeed(f"cat > /tmp/writer.sh <<'EOF'\n{writer}\nEOF")
            alpha.succeed("touch /tmp/acknowledged; (bash /tmp/writer.sh >/dev/null 2>&1 &)")
            before = started()
            switch("upgrade")
            wait_settled()
            after = started()
            assert all(after[name] != before[name] for name in members), (before, after)
            first, second = sorted(restarted(machine, "orders") for machine in members.values())
            assert first[1] < second[0], (first, second)
            primary = leader()
            assert query(primary, "SHOW archive_command") == "true"
            assert query(primary, "SHOW archive_mode") == "on"
            primary.wait_until_succeeds("idr-postgresql orders -XAtq -d shop -c \"SELECT 1 FROM pg_extension WHERE extname = 'vector'\" | grep -q 1", timeout=60)
            assert query(primary, "SELECT shobj_description('billing'::regrole, 'pg_authid')") == "accounts"
            assert query(primary, "SELECT pg_has_role('billing', 'pg_monitor', 'MEMBER')") == "t"
            count = int(alpha.succeed("wc -l < /tmp/acknowledged"))
            alpha.wait_until_succeeds(f"test $(wc -l < /tmp/acknowledged) -gt {count + 5}", timeout=60)

        with subtest("Envoy and PgBouncer move to new ports in their application's turn"):
            first, second = sorted(restarted(machine, "billing") for machine in members.values())
            assert first[1] < second[0], (first, second)
            for machine in members.values():
                machine.succeed("systemctl show billing -P Environment | grep -w PGPORT=6433")
                machine.succeed(client("billing", "SELECT 1"))
                machine.wait_until_succeeds(pool_exporter + " | grep -Fx 'pgbouncer_up 1'", timeout=30)
                for unit in ("billing-postgresql-billing", "billing-pgbouncer-billing"):
                    replica, helper = restarted(machine, "billing"), restarted(machine, unit)
                    assert replica[0] < helper[0] < helper[1] < replica[1], (replica, helper)

        with subtest("a crashed primary fails over without losing an acknowledged commit"):
            if leader() != beta:
                alpha.succeed(f"idr-postgresql orders patronictl switchover ${dbId} --candidate {names[beta]} --force")
            # Patroni promotes only the synchronous replica, which alpha
            # becomes a moment after the switchover.
            wait_settled()
            assert leader() == beta
            alpha.wait_until_succeeds(exporter + " | grep -Fx 'pg_replication_is_replica 1'", timeout=30)
            count = int(alpha.succeed("wc -l < /tmp/acknowledged"))
            alpha.wait_until_succeeds(f"test $(wc -l < /tmp/acknowledged) -gt {count + 5}", timeout=60)
            reader("t")
            beta.crash()
            with alpha.nested("waiting for alpha to lead"):
                retry(lambda _: patroni(alpha, "/patroni")["role"] == "primary", 90)
            alpha.wait_until_succeeds(exporter + " | grep -Fx 'pg_replication_is_replica 0'", timeout=30)
            count = int(alpha.succeed("wc -l < /tmp/acknowledged"))
            alpha.wait_until_succeeds(f"test $(wc -l < /tmp/acknowledged) -gt {count + 5}", timeout=60)
            alpha.wait_until_succeeds(client("billing", "INSERT INTO invoices VALUES (1)"), timeout=60)
            reader("f")
            alpha.succeed("touch /tmp/stop; sleep 1")
            acknowledged = set(alpha.succeed("cat /tmp/acknowledged").split())
            stored = set(alpha.succeed(client("shop", "SELECT id FROM entries")).split())
            missing = acknowledged - stored
            assert not missing, f"acknowledged commits lost: {sorted(missing)[:10]}"

        with subtest("the crashed member waits for the last leader and rejoins as a replica"):
            alpha.succeed("systemctl stop orders.service")
            beta.start()
            deployed_while_waiting(beta)
            beta.wait_until_succeeds("test \"$(idr-postgresql orders -XAtq -c 'SELECT pg_is_in_recovery()')\" = t", timeout=120)
            beta.succeed("jq -e '.ready == false' /run/idr-mesh-readiness/orders/status.json")
            alpha.succeed("systemctl start orders.service")
            wait_settled()
            wait_ready()
            reader("t")
            assert leader() == alpha
            beta.wait_until_succeeds(exporter + " | grep -Fx 'pg_replication_is_replica 1'", timeout=30)
            assert set(by_name) == {m["name"] for m in view()}

        with subtest("the running standby advertises its replacement address under the same name"):
            def standby_host():
                return next((m.get("host") for m in view() if m["name"] == names[beta]), None)

            old = standby_host()
            assert old
            beta.succeed("systemctl stop idr-mesh-agent", "rm /var/lib/idr-mesh-agent/orders/instance-id", "systemctl start idr-mesh-agent")
            retry(lambda _: standby_host() not in (None, old) and settled(), 120)
            assert leader() == alpha
            assert query(beta, "SELECT pg_is_in_recovery()") == "t"

        with subtest("the removed client and exporter lose access, and the client's database stays"):
            switch("removed")
            alpha.wait_until_succeeds("test \"$(idr-postgresql orders -XAtq -c \"SELECT rolcanlogin FROM pg_roles WHERE rolname = 'shop'\")\" = f", timeout=60)
            assert query(alpha, "SELECT rolcanlogin, pg_has_role(oid, 'pg_monitor', 'MEMBER'), "
                         f"has_database_privilege(oid, 'postgres', 'CONNECT') FROM pg_roles WHERE rolname = '{monitor}'") == "f|f|f"
            alpha.fail(client("shop", "SELECT 1"))
            assert query(alpha, "SELECT count(*) FROM pg_database WHERE datname = 'shop'") == "1"
      '';
    });
  };
}
