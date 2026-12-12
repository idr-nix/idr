# A major upgrade of the cluster `orders` on alpha and beta, from
# PostgreSQL 18 to 19 with pgvector, as the module's guide describes: the
# specialisation `upgrade` stands for the configuration that a deployment
# with --boot installs, and a switch to it for the deployment that follows.
# The leader's data moves in place, its backups go on in the upgraded stanza,
# and the replica copies it again.
top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.postgresql-upgrade = pkgs.testers.runNixOSTest ({
      postgresqlFixture,
      meshFixture,
      ...
    }: {
      imports = [(lib.modules.importApply ./fixture.nix {inherit top;})];
      name = "postgresql-upgrade";

      defaults = {
        system.services.orders = {
          imports = [postgresqlFixture.orders];
          idr.postgresql = {
            package = pkgs.postgresql_18.withPackages (ps: [ps.pgvector]);
            databases.shop = {
              owner = "postgres";
              extensions = ["vector"];
            };
            pgbackrest = {
              enable = true;
              # Each member's own disk, which serves while it leads.
              settings.global = {
                repo1-path = "/var/lib/postgresql-orders/repository";
                start-fast = true;
              };
            };
          };
        };
        specialisation.upgrade.configuration = {
          system.services.orders.idr.postgresql.package = lib.mkForce (pkgs.postgresql_19.withPackages (ps: [ps.pgvector]));
        };
      };

      nodes.alpha = {config, ...}: {
        system.services.orders.idr.postgresql.patroni.settings.name = "alpha";
        idr.etcd.clusters.main.rbac = config.system.services.orders.idr.postgresql.etcd.rbac;
      };

      testScript = ''
        ${meshFixture.script}
        ${postgresqlFixture.script}

        system = "/run/booted-system/specialisation/upgrade"

        def view():
            for machine in members.values():
                try:
                    return patroni(machine)["members"]
                except Exception:
                    pass
            return []

        def settled():
            ms = view()
            return sorted(m["role"] for m in ms) == ["leader", "sync_standby"] and all(m["state"] in ("running", "streaming") for m in ms)

        # The stanza's databases and backups, as pgBackRest reports them.
        def stanza(machine):
            return json.loads(machine.succeed("idr-postgresql orders pgbackrest info --output=json"))[0]

        start_all()
        alpha.wait_for_unit("idr-etcd-rbac-main.service")
        retry(lambda _: settled(), 180)
        # alpha leads, and its own disk holds the backups. Its loop waits
        # five minutes after a pass before it led.
        primary, replica = alpha, beta
        if next(m["name"] for m in view() if m["role"] == "leader") != "alpha":
            alpha.succeed("idr-postgresql orders patronictl switchover 666666666666 --candidate alpha --force")
            retry(lambda _: settled() and patroni(alpha, "/patroni").get("role") == "primary", 120)
        primary.succeed("systemctl restart orders-backup.service")

        with subtest("the leader holds data and a full backup on PostgreSQL 18"):
            primary.wait_until_succeeds("idr-postgresql orders -XAtq -d shop -c \"SELECT 1 FROM pg_extension WHERE extname = 'vector'\" | grep -q 1", timeout=60)
            query(primary, "CREATE TABLE entries (id int PRIMARY KEY, v vector(3)); INSERT INTO entries SELECT i, '[1,2,3]' FROM generate_series(1, 1000) i", database="shop")
            primary.wait_until_succeeds("grep -q 'idr_postgresql_backup_end_seconds{repo=\"1\",type=\"full\"}' /var/lib/postgresql-orders/metrics.prom", timeout=120)

        with subtest("the stopped leader's data moves to PostgreSQL 19"):
            replica.succeed("systemctl stop orders.service")
            primary.succeed("systemctl stop orders.service")
            assert "cleanly stopped primary" in replica.fail(f"idr-postgresql orders upgrade {system} 2>&1")
            primary.succeed(f"idr-postgresql orders upgrade {system}")
            primary.succeed(f"{system}/bin/switch-to-configuration test")
            retry(lambda _: patroni(primary, "/patroni").get("role") == "primary", 120)
            if patroni(primary, "/patroni").get("pending_restart"):
                primary.succeed("idr-postgresql orders patronictl restart 666666666666 --pending --force")
            assert query(primary, "SELECT count(*) FROM entries", database="shop") == "1000"
            assert query(primary, "SHOW server_version_num").startswith("19")

        with subtest("the backups go on in the upgraded stanza"):
            primary.succeed("systemctl restart orders-backup.service")
            def upgraded(_):
                info = stanza(primary)
                current = max(info["db"], key=lambda db: db["id"])
                return current["version"] == "19" and any(
                    backup["database"]["id"] == current["id"] and backup["type"] == "full"
                    for backup in info.get("backup", [])
                )
            retry(upgraded, 120)

        with subtest("the replica copies the upgraded leader"):
            replica.succeed("idr-postgresql orders rm -r /var/lib/postgresql-orders/pgdata")
            replica.succeed(f"{system}/bin/switch-to-configuration test")
            retry(lambda _: settled(), 180)
            assert query(replica, "SELECT count(*) FROM entries", database="shop") == "1000"
            primary.succeed("idr-postgresql orders rm -r /var/lib/postgresql-orders/pgdata-18")
      '';
    });
  };
}
