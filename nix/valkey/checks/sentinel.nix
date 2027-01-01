# A Valkey service with Sentinel on alpha, beta and gamma, alpha its first
# primary and gamma an arbiter, which runs the Sentinel alone, and the shop
# on beta, which finds the primary through the
# Sentinels while it writes: the formation of three members with an isolated first machine,
# a restart of the primary that hands its role over without losing a
# write, the loss of the primary's machine and its return as a replica, and
# a member that lost its data, which waits for a failover and restarts
# before completing its first copy as a replica;
# after each, the member's exporters serve its metrics.
top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.valkey-sentinel = pkgs.testers.runNixOSTest ({
      valkeyFixture,
      nodes,
      ...
    }: let
      inherit (valkeyFixture) value psk application gamma;
      dbId = "777777777777";
      shopId = "b1b1b1b1b1b1";
      python = pkgs.python3.withPackages (p: [p.valkey]);
      member = name: {
        imports = [top.self.modules.service.valkey];
        idr.mesh.id = dbId;
        idr.mesh.peers.${dbId}.psk = psk;
        idr.dataDirs.default.path = "/srv/orders";
        idr.valkey = {
          settings.appendonly = true;
          clients.shop = {
            meshId = shopId;
            inherit psk;
            passwords = [(value "shop-password")];
          };
          memberPasswords = [(value "members-password")];
          sentinel = {
            enable = true;
            # Two members hold the data, and gamma's Sentinel votes.
            arbiter = name == "gamma";
            monitor = {
              # After data loss the restart takes two seconds plus setup.
              # Observe the empty member refuse promotion before failover.
              down-after-milliseconds = 10000;
              # After a split vote, Sentinels retry at twice this timeout,
              # which by default is beyond the test's waits.
              failover-timeout = 10000;
            };
          };
        };
      };
      client = nodes.beta.system.services.shop.idr.valkey-client.shop;
      promql = import ../../telemetry/checks/promql.nix {inherit lib;};
      collected = lib.genAttrs ["alpha" "beta" "gamma"] (name: nodes.${name}.system.services.telemetry-collector.idr.telemetry.collector.inventory.sources.orders);
      operations = name: {inherit (collected.${name}.alerts) idr-valkey-operations;};
    in {
      imports = [(lib.modules.importApply ./fixture.nix {inherit top;})];
      name = "valkey-sentinel";

      defaults.imports = [(lib.modules.importApply ../../telemetry/checks/collector.nix {inherit top;})];
      nodes = lib.mkMerge [
        (lib.genAttrs ["alpha" "beta" "gamma"] (name: {
          system.services.orders = member name;
        }))
        {
          gamma = gamma;
          alpha.system.services.orders.imports = [./alert-tests.nix];
          beta = {
            system.services.orders.idr.valkey.settings.slave-priority = 42;
            system.services.shop = {
              imports = [top.self.modules.service.mesh nodes.alpha.system.services.orders.idr.valkey.clients.shop.module application];
              idr.mesh.id = shopId;
              idr.valkey-client.shop.primaryProxy = {
                enable = true;
                port = 6379;
              };
            };
            environment.systemPackages = [python];
          };
        }
      ];

      testScript = assert promql.tested "orders" nodes.alpha.system.services.orders (operations "alpha");
      # A ruler takes the group only if the members declare it alike.
      assert operations "alpha" == operations "beta";
      assert !(collected.gamma.alerts ? idr-valkey-operations); ''
        ${valkeyFixture.script}

        members = {"alpha": alpha, "beta": beta, "gamma": gamma}
        down = set()
        client = json.loads('${builtins.toJSON {
          inherit (client) host user;
          inherit (client.sentinel) port primaryName;
          password = client.password.path;
        }}')

        def proxied_write(expected):
            for listener in ["-s ${client.primaryProxy.socketPath}", "-h 127.0.0.1", "-h ::1"]:
                beta.wait_until_succeeds(in_app(beta, f"valkey-cli {listener} SET proxied {expected}") + " | grep -x OK", timeout=30)
            assert admin(members[expected], "GET proxied") == expected

        def address(machine):
            return machine.succeed("jq -r .state /srv/orders/instance-name.json").strip() + ".${dbId}.mesh"

        def info(machine, field, section="replication"):
            return next(l.split(":", 1)[1].strip() for l in admin(machine, f"INFO {section}").splitlines() if l.startswith(field + ":"))

        def priority(machine):
            return admin(machine, "CONFIG GET replica-priority").splitlines()[-1]

        # The member that the running Sentinels name, once they agree.
        def primary():
            named = set()
            for name, machine in members.items():
                if name in down:
                    continue
                status, answer = machine.execute("idr-valkey-cli orders --sentinel --raw SENTINEL GET-PRIMARY-ADDR-BY-NAME valkey")
                if status != 0 or len(answer.split()) != 2:
                    return None
                named.add(answer.split()[0])
            if len(named) != 1:
                return None
            return next((name for name, machine in members.items() if name not in down and address(machine) in named), None)

        def wait_primary(other_than=None, timeout=120):
            def named(_):
                p = primary()
                return p is not None and p != other_than and info(members[p], "role") == "master"
            retry(named, timeout)
            return primary()

        def wait_ready(machine, timeout=120):
            try:
                machine.wait_until_succeeds("jq -e .ready /run/idr-mesh-readiness/orders/status.json", timeout=timeout)
            except Exception:
                dump(machine)
                raise

        endpoints = json.loads('${builtins.toJSON (lib.mapAttrs (_: source: source.metrics) collected)}')

        # The metrics that the alerts read, from a healthy member with data.
        def signals(machine, scrape):
            role = info(machine, "role")

            def reported(_):
                lines = [line for line in machine.succeed(scrape).splitlines() if not line.startswith("#")]
                samples = {line.rpartition(" ")[0]: line.rpartition(" ")[2] for line in lines}
                links = [value for name, value in samples.items() if name.startswith("redis_master_link_up{")]
                return (
                    all(samples.get(f"redis_aof_{name}") == "1" for name in ["enabled", "last_write_status", "last_bgrewrite_status"])
                    and all(f"redis_{name}" in samples for name in ["rejected_connections_total", "memory_used_bytes", "memory_max_bytes", "mem_not_counted_for_eviction_bytes"])
                    and any(name.startswith("redis_instance_info{") and f'role="{role}"' in name and 'maxmemory_policy="noeviction"' in name for name in samples)
                    and links == (["1"] if role == "slave" else [])
                )

            retry(reported, 60)

        def exported(machine):
            machine.wait_for_unit("telemetry-collector.service")
            metrics = endpoints[machine.name]
            assert set(metrics) == ({"valkey-sentinel"} if machine is gamma else {"valkey", "valkey-sentinel"})
            for name, endpoint in metrics.items():
                line = "redis_up 1" if name == "valkey" else "redis_sentinel_masters 1"
                scrape = in_app(machine, f"${lib.getExe pkgs.curl} -sf http://{endpoint['address']}{endpoint['path']}", "telemetry-collector")
                machine.wait_until_succeeds(f"{scrape} | grep -qx '{line}'", timeout=60)
                if name == "valkey":
                    signals(machine, scrape)

        # The shop writes through the Sentinels for a while, in the
        # background.
        def write(prefix, seconds):
            beta.succeed(in_app(beta, f"${python}/bin/python3 ${./client.py} --host {client['host']} --port {client['port']} --primary {client['primaryName']} --user {client['user']} --password-file {client['password']} --prefix {prefix} --seconds {seconds} --out /tmp/{prefix}.json") + " >&2 &")

        def written(prefix, timeout=120):
            beta.wait_until_succeeds(in_app(beta, f"test -s /tmp/{prefix}.json"), timeout=timeout)
            return json.loads(beta.succeed(in_app(beta, f"cat /tmp/{prefix}.json")))["acknowledged"]

        # Every acknowledged write is on the primary.
        def kept(machine, keys):
            assert keys, "The shop wrote nothing."
            for i in range(0, len(keys), 200):
                chunk = keys[i:i + 200]
                assert int(admin(machine, "EXISTS " + " ".join(chunk))) == len(chunk), "An acknowledged write is lost."

        alpha.start()
        alpha.wait_for_unit("idr-etcd-rbac-main.service")

        with subtest("an isolated initial primary cannot start empty"):
            alpha.wait_until_succeeds("journalctl -u orders.service --grep 'Waiting for the Sentinels to agree'", timeout=120)
            alpha.wait_for_unit("multi-user.target", timeout=30)
            alpha.succeed("test $(systemctl show orders -P SubState) = running")
            alpha.wait_until_succeeds("jq -e '.ready == false' /run/idr-mesh-readiness/orders/status.json", timeout=30)
            alpha.fail("idr-valkey-cli orders PING")
            beta.start()
            gamma.start()

        with subtest("three fresh members form a deployment"):
            for machine in members.values():
                wait_ready(machine, 240)
            assert wait_primary() == "alpha"
            assert priority(beta) == "42"
            alpha.wait_until_succeeds("idr-valkey-cli orders --raw INFO replication | grep -q connected_slaves:1", timeout=60)
            for machine in members.values():
                machine.wait_until_succeeds("idr-valkey-cli orders --sentinel --raw SENTINEL PRIMARY valkey | grep -A1 -x num-other-sentinels | tail -n 1 | grep -x 2", timeout=60)
                exported(machine)
            beta.wait_for_unit("shop.service")
            proxied_write("alpha")

        with subtest("the exporter follows a Sentinel that restarts by itself"):
            crashed = beta.succeed("systemctl show orders-sentinel -P InvocationID").strip()
            beta.succeed("systemctl kill --signal=KILL orders-sentinel.service")
            beta.wait_until_succeeds(f"test $(systemctl show orders-sentinel -P InvocationID) != {crashed}", timeout=30)
            exported(beta)

        with subtest("a restart of the primary hands its role over without losing a write"):
            write("handover:", 25)
            beta.sleep(5)
            alpha.succeed("systemctl restart orders.service")
            alpha.succeed("journalctl -u orders.service --grep 'Handed the primary.s role over'")
            new = wait_primary(other_than="alpha")
            wait_ready(alpha)
            assert info(alpha, "role") == "slave"
            kept(members[new], written("handover:"))
            proxied_write(new)
            exported(alpha)

        with subtest("the primary's machine is lost and comes back as a replica"):
            lost = primary()
            # The shop runs on beta, which stays.
            if lost == "beta":
                admin(beta, "SENTINEL FAILOVER valkey COORDINATED", sentinel=True)
                lost = wait_primary(other_than="beta")
            write("crash:", 30)
            beta.sleep(5)
            # Keep the Sentinel identity and data, lose only the mesh IP.
            previous = address(members[lost])
            old_ip = members[lost].succeed("ip -n idr-mesh-orders -j -6 addr show dev idr-mesh scope global | jq -er '.[0].addr_info[] | select(.prefixlen == 128) | .local'").strip()
            members[lost].succeed("rm /var/lib/idr-mesh-agent/orders/instance-id")
            crash(members[lost], "orders")
            down.add(lost)
            new = wait_primary(other_than=lost)
            keys = written("crash:")
            proxied_write(new)
            assert int(admin(members[new], "EXISTS " + keys[-1])) == 1, "No write reached the new primary."
            down.remove(lost)
            members[lost].start()
            wait_ready(members[lost], 180)
            assert address(members[lost]) == previous
            members[lost].fail(f"ip -n idr-mesh-orders -6 addr show dev idr-mesh | grep -F '{old_ip}/128'")
            assert info(members[lost], "role") == "slave"
            exported(members[lost])

        with subtest("a member that lost its data waits for a failover and joins as a replica"):
            lost = primary()
            machine = members[lost]
            previous_priority = priority(machine)
            write("loss:", 10)
            keys = written("loss:")
            assert int(admin(machine, "WAIT 1 5000")) == 1
            # Hold back the first snapshot from the new primary until the
            # empty replica has restarted with its append-only files.
            admin(beta if machine is alpha else alpha, "CONFIG SET repl-diskless-sync-delay 120")
            # Restarted before the Sentinels see it down, it would start
            # empty as the primary that they still name.
            machine.succeed("systemctl kill --signal=KILL orders.service && rm -rf /srv/orders/data/*")
            machine.wait_until_succeeds("journalctl -u orders.service --grep 'fail over from this member'", timeout=60)
            new = wait_primary(other_than=lost)
            members[new].wait_until_succeeds("idr-valkey-cli orders --raw INFO replication | grep -q state=wait_bgsave", timeout=60)
            machine.succeed("test -f /srv/orders/data/appendonlydir/appendonly.aof.manifest")
            assert priority(machine) == "0"

        with subtest("a crash during the first copy keeps the snapshot that Valkey received"):
            machine.succeed("systemctl kill --signal=KILL orders.service && head -c 8192 /dev/urandom > /srv/orders/data/dump.rdb")
            machine.wait_until_succeeds("test -s /srv/orders/data/dump.rdb.received", timeout=60)
            received = machine.succeed("sha256sum /srv/orders/data/dump.rdb.received")

        with subtest("a restart during the first copy keeps the empty replica out of failovers"):
            # The snapshot is renamed before startup finishes. Let systemd arm
            # the drain hook for this invocation before requesting another stop.
            machine.wait_for_unit("idr-mesh-drain@orders.service", timeout=30)
            machine.succeed("systemctl restart orders.service")
            machine.wait_until_succeeds("idr-valkey-cli orders --raw INFO replication | grep -q master_link_status:down", timeout=60)
            assert admin(machine, "DBSIZE") == "0"
            assert priority(machine) == "0"
            run_id = info(machine, "run_id", "server")
            gamma.wait_until_succeeds(f"idr-valkey-cli orders --sentinel --raw SENTINEL REPLICAS valkey | grep -Fx {run_id}", timeout=30)
            assert "NOGOODSLAVE" in admin(gamma, "SENTINEL FAILOVER valkey", sentinel=True)
            assert machine.succeed("sha256sum /srv/orders/data/dump.rdb.received") == received
            admin(members[new], "CONFIG SET repl-diskless-sync-delay 0")
            wait_ready(machine, 120)
            assert priority(machine) == previous_priority != "0"
            machine.fail("test -e /srv/orders/data/dump.rdb.received")
            kept(members[new], keys)
            kept(machine, keys)
            assert admin(machine, "DBSIZE") == admin(members[new], "DBSIZE")
            exported(machine)
      '';
    });
  };
}
