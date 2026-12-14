# The same role on three machines, with two members per machine so that
# simply pairing registrations could put a whole shard on one machine.
top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.valkey-automatic = pkgs.testers.runNixOSTest ({valkeyFixture, ...}: let
      id = "999999999999";
      member = name: {
        imports = [top.self.modules.service.valkey];
        idr.mesh.id = id;
        idr.mesh.peers.${id}.psk = valkeyFixture.psk;
        idr.dataDirs.default.path = "/srv/${name}";
        idr.valkey = {
          memberPasswords = [(valkeyFixture.value "members-password")];
          cluster = {
            enable = true;
            replicasPerShard = 1;
          };
        };
        systemd.service.wantedBy = lib.mkOverride 900 [];
      };
    in {
      imports = [(lib.modules.importApply ./fixture.nix {inherit top;})];
      name = "valkey-automatic";
      nodes = lib.mkMerge [
        (lib.genAttrs ["alpha" "beta" "gamma"] (_: {
          system.services = lib.genAttrs ["first" "second" "extra"] member;
        }))
        {inherit (valkeyFixture) gamma;}
      ];

      testScript = ''
        ${valkeyFixture.script}
        start_all()
        alpha.wait_for_unit("idr-etcd-rbac-main.service")
        # Stop the namespace to withdraw registration. Stopping only the
        # server keeps the member registered for an ordinary restart.
        for m in [alpha, beta, gamma]:
            m.succeed("systemctl stop idr-mesh-netns@extra.service")
        initial = [(m, unit) for m in [alpha, beta, gamma] for unit in ["first", "second"]]

        def start(machine, unit):
            machine.succeed(f"systemctl start --no-block {unit}.service")

        def node(machine, unit):
            return admin(machine, "CLUSTER MYID", unit)

        def table(count):
            def current(_):
                rows = [line.split() for line in admin(alpha, "CLUSTER NODES", "first").splitlines()]
                replicas = [row for row in rows if "slave" in row[2]]
                return (len(rows) == count and all(row[7] == "connected" for row in rows)
                        and len(replicas) == count // 2 and all(row[3] != "-" for row in replicas))
            retry(current, timeout_seconds=90)
            return {row.split()[0]: row.split() for row in admin(alpha, "CLUSTER NODES", "first").splitlines()}

        with subtest("the initial three shards wait for all six instances"):
            for m, unit in initial[:-1]:
                start(m, unit)
            pending_file = "/var/lib/idr-mesh/shared/first/*/values/${id}/valkey-shards.json"
            def pending(_):
                status, text = alpha.execute(f"cat {pending_file}")
                return status == 0 and len(json.loads(text)["value"]["layout"]["pending"]) == 5
            retry(pending, timeout_seconds=90)
            alpha.fail("idr-valkey-cli first PING")
            start(*initial[-1])
            for m, unit in initial:
                m.wait_for_unit(f"{unit}.service", timeout=120)
            nodes = {node(m, unit): (m, unit) for m, unit in initial}
            rows = table(6)
            owners = {i: row[8:] for i, row in rows.items() if row[8:]}
            assert len(owners) == 3 and {nodes[i][0].name for i in owners} == {"alpha", "beta", "gamma"}, rows
            for i, row in rows.items():
                if i not in owners:
                    assert row[3] in owners and nodes[i][0] != nodes[row[3]][0], rows
            alpha.wait_until_succeeds("idr-valkey-cli first --cluster check ${id}.mesh:6379", timeout=30)

        with subtest("a new shard receives an equal share once its replica is ready"):
            import binascii
            key = next(str(n) for n in range(1000000) if binascii.crc_hqx(str(n).encode(), 0) % 16384 == 0)
            donor = next(i for i in owners if owners[i][0].startswith("0-"))
            source, service = nodes[donor]
            assert admin(source, f"SET {key} kept", service) == "OK"
            # A candidate that stopped before it had a partner cannot
            # count as the second member of the next pair.
            start(gamma, "extra")
            alpha.wait_until_succeeds(f"jq -e '.value.layout.pending | length == 1' {pending_file}", timeout=60)
            gamma.succeed("systemctl stop idr-mesh-netns@extra.service")
            for m in [alpha, beta]:
                m.wait_until_succeeds(in_app(m, "jq -e '.members | length == 5' /run/idr-mesh/peers/${id}.json", "first"), timeout=60)
            start(alpha, "extra")
            alpha.wait_until_succeeds(f"jq -e '.value.layout.pending | length == 2' {pending_file}", timeout=60)
            assert len(admin(alpha, "CLUSTER NODES", "first").splitlines()) == 6
            assert admin(source, f"GET {key}", service) == "kept"
            start(beta, "extra")
            for m in [alpha, beta]:
                m.wait_for_unit("extra.service", timeout=90)
            alpha.wait_until_succeeds(f"jq -e '(.value.layout.groups | length) == 4 and .value.rebalance == null' {pending_file}", timeout=120)
            rows = table(8)
            pair = {node(m, "extra"): m for m in [alpha, beta]}
            assert sum(rows[i][3] in pair for i in pair) == 1, rows
            def slots(row):
                ranges = [list(map(int, spec.split("-"))) for spec in row[8:]]
                return sum(r[-1] - r[0] + 1 for r in ranges)
            assert sorted(map(slots, rows.values())) == [0]*4 + [4096]*4, rows
            target = next(i for i in pair if rows[i][8:])
            assert admin(pair[target], f"GET {key}", "extra") == "kept"
            alpha.wait_until_succeeds("idr-valkey-cli first --cluster check ${id}.mesh:6379", timeout=30)

            # An operator moving a slot away must not trigger a refill.
            assert admin(pair[target], f"CLUSTER MIGRATESLOTS SLOTSRANGE 0 0 NODE {donor}", "extra") == "OK"
            retry(lambda _: admin(source, f"GET {key}", service) == "kept", timeout_seconds=60)

        with subtest("a returning replica keeps its node and shard"):
            replica = next(i for i, row in rows.items() if row[3] in owners)
            m, unit = nodes[replica]
            mesh_id = f"/var/lib/idr-mesh-agent/{unit}/instance-id"
            before = m.succeed(f"cat {mesh_id}")
            m.succeed(f"systemctl stop idr-mesh-netns@{unit}.service")
            m.wait_until_fails(f"test -e /run/idr-mesh-agent/registered/{unit}", timeout=60)
            m.succeed(f"rm {mesh_id}", f"systemctl start --no-block {unit}.service")
            m.wait_until_succeeds(f"test -e {mesh_id} && systemctl is-active {unit}.service", timeout=90)
            assert m.succeed(f"cat {mesh_id}") != before
            assert node(m, unit) == replica
            assert table(8)[replica][3] == rows[replica][3]
            assert slots(table(8)[target]) == 4095
      '';
    });
  };
}
