# Changes to a running cluster while an application writes to it: a new
# client and an authentication line apply without a restart, changed flags
# restart the nodes one at a time, and a node that lost its data rejoins by
# itself. A node waits for the others at its first start and without a quorum.
# The masters stay the same when the mesh loses their record.
top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.yugabytedb-lifecycle = pkgs.testers.runNixOSTest ({
      meshFixture,
      yugabytedbFixture,
      ...
    }: let
      inherit (yugabytedbFixture) ids psk application names;
      sleeping = ["${pkgs.pkgsLinux.coreutils}/bin/sleep" "infinity"];
      # Inserts rows one after another. A row that it cannot write within
      # 30 seconds, connecting again as often as it needs, is a failure.
      writer =
        pkgs.pkgsLinux.writers.writePython3 "writer" {
          libraries = ps: [ps.psycopg];
          flakeIgnore = ["E501"];
        } ''
          import time

          import psycopg

          written = 0
          since = time.monotonic()
          while True:
              try:
                  with psycopg.connect(connect_timeout=3, autocommit=True) as db:
                      db.execute("CREATE TABLE IF NOT EXISTS writes (id int PRIMARY KEY)")
                      while True:
                          db.execute("INSERT INTO writes VALUES (%s) ON CONFLICT DO NOTHING", (written + 1,))
                          written += 1
                          if time.monotonic() - since > 30:
                              with open("/run/writer/failed", "a") as file:
                                  file.write(f"{written}: after {time.monotonic() - since:.0f} s\n")
                          since = time.monotonic()
                          with open("/run/writer/written", "w") as file:
                              file.write(str(written))
                          time.sleep(0.2)
              except Exception as error:
                  if time.monotonic() - since > 30:
                      with open("/run/writer/failed", "a") as file:
                          file.write(f"{written}: {error}\n")
                      since = time.monotonic()
                  time.sleep(1)
        '';
      # A rule for the role report with a random marker, which tells where
      # the secret appears.
      report = method: "echo \"host all report all ${method} # $(od -An -N16 -tx1 /dev/urandom | tr -d ' \\n')\"";
      client = {config, ...}: {
        idr.secrets.report.exec = lib.mkDefault (report "trust");
        idr.yugabytedb = {
          clients.audit = {
            meshId = ids.audit;
            inherit psk;
          };
          ysql.roles.report.options.LOGIN = true;
          settings.tserver = {
            ysql_hba_conf_csv = [config.idr.secrets.report "host all report all trust"];
            ysql_ident_conf_csv = [];
          };
        };
      };
      rotated.idr.secrets.report.exec = report "reject";
      flags.idr.yugabytedb.settings = lib.genAttrs ["master" "tserver"] (_: {max_log_size = 100;});
    in {
      imports = [(lib.modules.importApply ./fixture.nix {inherit top;})];
      name = "yugabytedb-lifecycle";

      nodes.alpha = {
        # The mesh registers a namespace even while its database is stopped.
        systemd.services = lib.genAttrs ["idr-mesh-netns@db-2" "idr-mesh-netns@db-3"] (_: {wantedBy = lib.mkForce [];});
        specialisation = {
          first.configuration.system.services.db-1.systemd.service.wantedBy = lib.mkOverride 800 ["multi-user.target"];
          client.configuration.system.services = lib.genAttrs names (_: client);
          rotated.configuration.system.services = lib.genAttrs names (_: {imports = [client rotated];});
          flags.configuration.system.services = lib.genAttrs names (_: {imports = [client rotated flags];});
        };
        system.services = lib.genAttrs names (_: {idr.yugabytedb.settings.tserver.ysql_ident_conf_csv = lib.mkDefault ["lab report report"];});
        # The fixture's etcd access follows the machines' own configurations,
        # without the client that the specialisations add.
        idr.etcd.clusters.main.rbac.roles.mesh-alpha.permissions = [
          {
            target = "/idr/mesh/${meshFixture.prefix}/services/${ids.audit}/";
            prefix = true;
          }
        ];
      };
      nodes.beta = {nodes, ...}: let
        clients = name: nodes.alpha.specialisation.client.configuration.system.services.db-1.idr.yugabytedb.clients.${name}.module;
      in {
        systemd.services."idr-mesh-netns@db-4".wantedBy = lib.mkForce [];
        virtualisation.memorySize = lib.mkForce 4096;
        system.services = {
          db-4.imports = [(yugabytedbFixture.database "db-4") client rotated flags];
          shop = lib.recursiveUpdate (application ids.shop [(clients "shop")] [writer]) {
            systemd.service.serviceConfig.RuntimeDirectory = "writer";
          };
          audit = application ids.audit [(clients "audit")] sleeping;
        };
      };

      testScript =
        meshFixture.script
        + yugabytedbFixture.script
        + ''
          import ipaddress
          import time

          def assert_waiting():
              alpha.succeed("test $(systemctl show db-1 -P SubState) = running")
              assert not ready("db-1")

          setup_mesh()
          with subtest("a switch finishes while the first node waits for the others"):
              alpha.succeed("/run/booted-system/specialisation/first/bin/switch-to-configuration test", timeout=60)
              assert_waiting()
              alpha.succeed("test ! -e /run/idr-yugabytedb-db-1-endpoints.json")

          start_cluster()

          def endpoints(machine, db):
              return json.loads(machine.succeed(f"cat /run/idr-yugabytedb-{db}-endpoints.json"))

          initial = [endpoints(alpha, db) for db in dbs]
          assert len({node["name"] for node in initial}) == 3
          assert all(node["selected"] and node["masterAddresses"] == initial[0]["masterAddresses"] for node in initial)

          beta.succeed("systemctl start shop")
          wait_registered(beta, "shop")
          beta.wait_until_succeeds("test $(cat /run/writer/written) -gt 10", timeout=120)

          # The writer reports a blocked row only once it has written it.
          def await_write():
              written = int(beta.succeed("cat /run/writer/written"))
              beta.wait_until_succeeds(f"test $(cat /run/writer/written) -gt {written}", timeout=60)

          def assert_writing():
              await_write()
              beta.succeed("test ! -e /run/writer/failed")

          def invocations(unit):
              return {db: alpha.succeed(f"systemctl show --property=InvocationID --value {unit.format(db)}").strip() for db in dbs}

          def data(db, file):
              return f"/var/lib/private/idr-yugabytedb-{db}/tserver/pg_data/{file}"

          def servers_running():
              return invocations("{}"), {db: alpha.succeed(f"head -n 1 {data(db, 'postmaster.pid')}") for db in dbs}

          def report(node):
              return "(" + sql("audit", "SELECT 'in'", f"PGUSER=report PGDATABASE=yugabyte PGHOST={node['host']}") + " 2>&1 || true)"

          # The marker of each node's secret rule, which only the node's own
          # files hold.
          def markers():
              found = []
              for db in dbs:
                  flagfile = f"/run/idr-yugabytedb-{db}-auth.flags"
                  assert alpha.succeed(f"stat -c '%a %U' {flagfile}").split() == ["600", f"idr-yugabytedb-{db}"]
                  alpha.succeed(f"test $(grep -Ec 'ysql_(hba|ident)_conf_csv' /run/idr-yugabytedb-{db}/tserver.flags) = 0")
                  found.append(alpha.succeed(f"grep -Eo '[0-9a-f]{{32}}' {flagfile}").strip())
                  alpha.wait_until_succeeds(f"grep -F {found[-1]} {data(db, 'ysql_hba.conf')}", timeout=30)
              return found

          servers = servers_running()
          alpha.succeed("systemd-run --unit=commands --setenv=PATH=$PATH sh -c 'while true; do grep -ahF yb-ts-cli /proc/[0-9]*/cmdline | tr \\\\0 \\\\n >> /tmp/commands; done'")

          with subtest("a new client and authentication lines apply without a restart"):
              for db in dbs:
                  alpha.succeed(f"grep -Fx 'lab report report' {data(db, 'ysql_ident.conf')}")
              alpha.succeed("/run/booted-system/specialisation/client/bin/switch-to-configuration test")
              assert servers_running() == servers
              for db in dbs:
                  alpha.wait_until_succeeds(f"grep -Fx 'host all report all trust' /var/lib/private/idr-yugabytedb-{db}/tserver/pg_data/ysql_hba.conf", timeout=30)
                  alpha.fail(f"grep -F 'lab report report' {data(db, 'ysql_ident.conf')}")
              beta.succeed("systemctl start audit")
              wait_registered(beta, "audit")
              beta.wait_until_succeeds(sql("audit", "SELECT current_user || current_database()") + " | grep -x auditaudit", timeout=120)

          with subtest("another secret in an authentication line applies without a restart"):
              secrets = markers()
              for node in initial:
                  beta.wait_until_succeeds(report(node) + " | grep -x in", timeout=60)
              alpha.succeed("/run/booted-system/specialisation/rotated/bin/switch-to-configuration test")
              for node in initial:
                  beta.wait_until_succeeds(report(node) + " | grep 'pg_hba.conf rejects connection'", timeout=30)
              assert servers_running() == servers
              alpha.succeed("systemctl stop commands")
              secrets += markers()
              assert len(set(secrets)) == 6, secrets
              commands = alpha.succeed("cat /tmp/commands")
              journal = alpha.succeed("journalctl --output=cat")
              assert "refresh_flags" in commands and "set_flag" in commands
              assert not any(secret in commands or secret in journal for secret in secrets)

          with subtest("a reload with unusable rules fails and keeps the old ones"):
              secret = alpha.succeed("jq -r '.flags.ysql_hba_conf_csv.csv[].file? // empty' /etc/system-services/db-1/rules.json").strip()
              alpha.succeed(f"cp {secret} /tmp/report")
              for rules in ["host all report all trust\\n# another line", "host all report all trust\\r", "host all report all unknown", "host all report all radius radiusservers=::1 \"radiussecrets=a b\""]:
                  alpha.succeed(f"printf '{rules}' > {secret}")
                  alpha.fail("systemctl reload db-1")
                  beta.succeed(report(initial[0]) + " | grep 'pg_hba.conf rejects connection'")
              alpha.succeed(f"cp /tmp/report {secret}", "systemctl reload db-1")
              assert servers_running() == servers

          with subtest("changed flags restart the nodes one at a time"):
              servers = invocations("{}")
              masters = invocations("{}-master")
              written = int(beta.succeed("cat /run/writer/written"))
              switched = alpha.succeed("date +%s").strip()
              alpha.succeed("systemd-run --unit=sampler --setenv=PATH=$PATH sh -c 'while true; do idr-mesh status | jq -c \"[.workloads[\\\"db-1\\\", \\\"db-2\\\", \\\"db-3\\\"].ready]\" >> /tmp/ready; sleep 1; done'")
              try:
                  alpha.succeed("/run/booted-system/specialisation/flags/bin/switch-to-configuration test")
              except Exception:
                  print(alpha.execute(f"journalctl --since=@{switched} --no-pager -u 'idr-mesh-drain@db-*' -o cat")[1])
                  raise
              for db in dbs:
                  wait_ready(alpha, db)
              alpha.succeed("systemctl stop sampler")
              samples = [json.loads(line) for line in alpha.succeed("cat /tmp/ready").splitlines()]
              assert all(sample.count(False) <= 1 for sample in samples), samples
              assert any(False in sample for sample in samples), samples
              after = invocations("{}")
              assert all(after[db] != servers[db] for db in dbs), (servers, after)
              assert all(invocations("{}-master")[db] != masters[db] for db in dbs)
              alpha.succeed(f"journalctl --unit='db-*-master.service' --since=@{switched} --grep 'Received Leader stepdown RPC: tablet_id: \"0{{32}}\"'")
              for db in dbs:
                  alpha.succeed(f"test $(journalctl --unit={db}.service --since=@{switched} --output=cat | grep -cx 'Started YugabyteDB tablet server of {db}.') -eq 1")
              acknowledged = int(beta.succeed("cat /run/writer/written"))
              assert acknowledged > written
              beta.succeed(sql("shop", f"SELECT count(*) >= {acknowledged} FROM writes") + " | grep -x t")
              assert_writing()

          with subtest("a node restarts while another master's name is missing"):
              node = initial[2]
              lookup = f"getent ahostsv6 {node['host']}"

              def check_address(address):
                  addresses = inside(lookup, "db-2") + " | cut -d' ' -f1 | sort -u"
                  alpha.wait_until_succeeds(f'test "$({addresses})" = {ipaddress.IPv6Address(address)}', timeout=60)

              def identities():
                  ids = []
                  for command in ["list_all_masters", "list_all_tablet_servers"]:
                      listing = alpha.succeed(f"idr-yugabytedb db-1 yb-admin {command}")
                      matches = [line.split()[0] for line in listing.splitlines() if node["host"] in line and "ALIVE" in line]
                      assert len(matches) == 1, listing
                      ids.extend(matches)
                  return ids

              original = identities()
              check_address(node["address"])
              beta.succeed(inside(lookup, "shop"))
              alpha.succeed("systemctl stop db-3 db-3-master idr-mesh-netns@db-3.service")
              alpha.wait_until_fails("test -e /run/idr-mesh-agent/registered/db-3", timeout=60)
              check_address("ff00::")
              alpha.fail(inside("getent ahostsv6 unknown.${ids.db}.mesh", "db-2"))
              beta.wait_until_fails(inside(lookup, "shop"), timeout=60)
              assert_writing()
              written = int(beta.succeed("cat /run/writer/written"))
              alpha.succeed("systemctl stop db-2 db-2-master", "systemctl start db-2", timeout=90)
              wait_ready(alpha, "db-2")
              restarted = invocations("{}")["db-2"]
              rows = sql("shop", f"SELECT count(*) = {written} FROM writes WHERE id <= {written}", f"PGHOST={initial[1]['host']}") + " | grep -x t"
              beta.wait_until_succeeds(rows, timeout=60)
              # Without db-3, the cluster had no quorum until db-2 was back.
              await_write()
              beta.succeed("rm -f /run/writer/failed")

          with subtest("the missing master returns, moves to a new address and takes the lead"):
              alpha.succeed("systemctl start db-3")
              wait_ready(alpha, "db-3")
              running = invocations("{}")["db-3"]
              alpha.succeed("systemctl stop idr-mesh-agent", "rm /var/lib/private/idr-mesh-agent/db-3/instance-id", "systemctl start idr-mesh-agent")
              wait_registered(alpha, "db-3")
              alpha.wait_until_succeeds(f"test $(systemctl show db-3 -P InvocationID) != {running} && systemctl is-active db-3", timeout=120)
              moved = endpoints(alpha, "db-3")
              assert moved["address"] != node["address"]
              assert moved == dict(node, address=moved["address"])
              wait_ready(alpha, "db-3")
              check_address(moved["address"])
              assert identities() == original
              initial[2] = moved
              yb = "idr-yugabytedb db-1 yb-admin"
              alpha.succeed(f"{yb} master_leader_stepdown {original[0]}")
              alpha.wait_until_succeeds(f"{yb} list_all_masters | grep '^{original[0]}.*LEADER'", timeout=30)
              # The leader initially treats every known tablet server as live.
              # Require a fresh heartbeat from the one that restarted.
              time.sleep(2)
              alpha.wait_until_succeeds(
                  f"{yb} list_all_tablet_servers | grep -F '{initial[1]['host']}' | grep -E '[[:space:]][01][.][0-9]+s[[:space:]]+ALIVE'",
                  timeout=30,
              )
              assert invocations("{}")["db-2"] == restarted
              beta.succeed(rows)
              assert_writing()

          with subtest("a node that lost its data rejoins by itself"):
              before = alpha.succeed("idr-yugabytedb db-1 yb-admin list_all_masters")
              alpha.succeed("systemctl stop db-3 db-3-master")
              # Exercise the database's own veto independently of mesh admission.
              check = alpha.succeed("jq -er '.restartCheck[0]' /etc/idr-mesh/rolling/db-1.json").strip()
              refusal = alpha.fail(f"{check} 2>&1")
              assert "are_nodes_safe_to_take_down" in refusal and "quorum" in refusal, refusal
              alpha.succeed("rm -rf /var/lib/private/idr-yugabytedb-db-3/master /var/lib/private/idr-yugabytedb-db-3/tserver")
              alpha.succeed("systemctl start --no-block db-3")
              wait_ready(alpha, "db-3")
              masters = alpha.succeed("idr-yugabytedb db-1 yb-admin list_all_masters")
              print(before, masters)
              assert len([line for line in masters.splitlines() if "ALIVE" in line and ("LEADER" in line or "FOLLOWER" in line)]) == 3, masters
              written = int(beta.succeed("cat /run/writer/written"))
              beta.succeed(sql("shop", f"SELECT count(*) >= {written} FROM writes") + " | grep -x t")
              assert_writing()

          with subtest("the nodes restore the mesh's lost record of their masters"):
              key = f"{scope}${ids.db}/shared/yb-masters"
              record = admin + f"get --print-value-only {key}"
              masters = alpha.succeed(record).strip()
              running = invocations("{}")
              alpha.succeed(admin + f"del {key}")
              alpha.wait_until_succeeds(f"test \"$({record})\" = '{masters}'", timeout=60)
              assert invocations("{}") == running

          with subtest("a returning node waits for a quorum and keeps its data"):
              written = int(beta.succeed("cat /run/writer/written"))
              alpha.succeed("systemctl stop " + " ".join(f"{db} {db}-master" for db in dbs))
              # An empty node comes first, before any that knows the masters.
              alpha.succeed(admin + f"del {key}")
              # The VMs have independent RTCs. Match the cluster's clock before
              # beta starts its first server with YugabyteDB's 500 ms limit.
              beta.succeed("date --set=@" + alpha.succeed("date +%s.%N").strip())
              beta.succeed("systemctl start db-4")
              alpha.wait_until_succeeds(f"{record} | jq -e '.candidates | length == 1'", timeout=60)
              alpha.succeed("systemctl start db-1", timeout=120)
              assert_waiting()
              alpha.succeed("systemctl start --no-block db-2 db-3")
              for db in dbs:
                  alpha.wait_for_unit(f"{db}.service", timeout=300)
                  wait_ready(alpha, db)
              beta.wait_until_succeeds(sql("shop", f"SELECT count(*) >= {written} FROM writes") + " | grep -x t", timeout=60)
              for db in dbs:
                  alpha.succeed(f"test $(systemctl show {db} -P NRestarts) = 0")
              assert alpha.succeed(record).strip() == masters
              assert [endpoints(alpha, db) for db in dbs] == initial

          with subtest("the empty node joins as a tablet server"):
              wait_ready(beta, "db-4")
              extra = endpoints(beta, "db-4")
              assert not extra["selected"] and extra["masterAddresses"] == initial[0]["masterAddresses"]
              beta.fail("systemctl is-active db-4-master")
              servers = alpha.succeed("idr-yugabytedb db-1 yb-admin list_all_tablet_servers")
              assert any(extra["host"] in line and "ALIVE" in line for line in servers.splitlines()), servers
        '';
    });
  };
}
