# A Valkey Cluster of three shards on alpha, beta and gamma, each machine
# the preferred primary of one shard and the replica of another, and the
# shop on beta, which writes through the cluster's redirects: the formation
# of six members with a delayed machine, a restart of a primary that hands its shard
# over and takes it back without losing a write, the loss of a machine,
# whose shards fail over, and its return as their primary, and a member that
# lost its data, which joins under a new node ID that replaces the former in
# every member's table.
top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.valkey-cluster = pkgs.testers.runNixOSTest ({
      valkeyFixture,
      nodes,
      ...
    }: let
      inherit (valkeyFixture) value psk application gamma;
      dbId = "888888888888";
      shopId = "b2b2b2b2b2b2";
      python = pkgs.python3.withPackages (p: [p.valkey]);
      # Each machine's shards, and whether it is their preferred primary.
      placement = {
        alpha = {
          a = true;
          c = false;
        };
        beta = {
          b = true;
          a = false;
        };
        gamma = {
          c = true;
          b = false;
        };
      };
      member = shard: primary: {
        imports = [top.self.modules.service.valkey];
        idr.mesh.id = dbId;
        idr.mesh.peers.${dbId}.psk = psk;
        idr.dataDirs.default.path = "/srv/cache-${shard}";
        idr.valkey = {
          settings = {
            appendonly = true;
            cluster-node-timeout = 3000;
          };
          clients.shop = {
            meshId = shopId;
            inherit psk;
            passwords = [(value "shop-password")];
          };
          memberPasswords = [(value "members-password")];
          cluster = {
            enable = true;
            shards = lib.mapAttrs (_: members: lib.length members) (lib.zipAttrs (lib.attrValues placement));
            inherit shard primary;
          };
        };
      };
      client = nodes.beta.system.services.shop.idr.valkey-client.shop;
    in {
      imports = [(lib.modules.importApply ./fixture.nix {inherit top;})];
      name = "valkey-cluster";

      nodes = lib.mkMerge [
        (lib.mapAttrs (_: shards: {
            system.services = lib.mapAttrs' (shard: primary: lib.nameValuePair "cache-${shard}" (member shard primary)) shards;
          })
          placement)
        {
          inherit gamma;
          beta = {
            system.services.shop = {
              imports = [top.self.modules.service.mesh nodes.alpha.system.services.cache-a.idr.valkey.clients.shop.module application];
              idr.mesh.id = shopId;
            };
            environment.systemPackages = [python];
          };
        }
      ];

      testScript = ''
        ${valkeyFixture.script}
        hosts = {"alpha": alpha, "beta": beta, "gamma": gamma}
        placement = json.loads('${builtins.toJSON placement}')
        down = set()
        client = json.loads('${builtins.toJSON {
          inherit (client) host port user cluster;
          password = client.password.path;
        }}')
        assert client["cluster"]

        def instances(primary=None):
            return [(hosts[name], shard) for name, shards in placement.items() if name not in down for shard, preferred in shards.items() if primary in (None, preferred)]

        def field(machine, shard, command, name):
            return next(l.split(":", 1)[1].strip() for l in admin(machine, command, service=f"cache-{shard}").splitlines() if l.startswith(name + ":"))

        def role(machine, shard):
            return field(machine, shard, "INFO replication", "role")

        def wait_ready(machine, shard, timeout=120):
            try:
                machine.wait_until_succeeds(f"jq -e .ready /run/idr-mesh-readiness/cache-{shard}/status.json", timeout=timeout)
            except Exception:
                dump(machine, f"cache-{shard}")
                raise

        # Every preferred primary has its shard, with its replica.
        def placed():
            for machine, shard in instances(primary=True):
                # A member in sync is ready before it takes its role back.
                retry(lambda _: role(machine, shard) == "master", timeout_seconds=60)
                # A connection to a crashed VM can outlive the replica's
                # return on its new mesh address.
                retry(lambda _: field(machine, shard, "INFO replication", "connected_slaves") == "1", timeout_seconds=90)

        def exported(machine, shard):
            machine.wait_until_succeeds(f"nsenter --net=/run/idr-mesh-netns/cache-{shard}/namespace ${lib.getExe pkgs.curl} -sf http://[::1]:9121/metrics | grep -qx 'redis_cluster_state 1'", timeout=60)

        # The shop writes through the cluster for a while, in the background.
        def write(prefix, seconds):
            beta.succeed(in_app(beta, f"${python}/bin/python3 ${./client.py} --host {client['host']} --port {client['port']} --user {client['user']} --password-file {client['password']} --prefix {prefix} --seconds {seconds} --out /tmp/{prefix}.json") + " >&2 &")

        def written(prefix, timeout=120):
            beta.wait_until_succeeds(in_app(beta, f"test -s /tmp/{prefix}.json"), timeout=timeout)
            return json.loads(beta.succeed(in_app(beta, f"cat /tmp/{prefix}.json")))["acknowledged"]

        # Every acknowledged write is on a primary.
        def kept(prefix, keys):
            assert keys, "The shop wrote nothing."
            stored = set()
            for machine, shard in instances():
                if role(machine, shard) == "master":
                    stored.update(admin(machine, f"--scan --pattern '{prefix}*'", service=f"cache-{shard}").split())
            assert set(keys) <= stored, "An acknowledged write is lost."

        alpha.start()
        beta.start()
        alpha.wait_for_unit("idr-etcd-rbac-main.service")

        with subtest("a partial mesh cannot form the cluster"):
            alpha.wait_until_succeeds("journalctl -u cache-a-join.service --grep 'Waiting for all declared members'", timeout=120)
            alpha.wait_until_succeeds(in_app(alpha, "jq -e '.members | length == 3' /run/idr-mesh/peers/${dbId}.json", "cache-a"), timeout=90)
            alpha.sleep(5)
            assert field(alpha, "a", "CLUSTER INFO", "cluster_slots_assigned") == "0"
            alpha.succeed("test $(systemctl show cache-a -P SubState) = running",
                          "jq -e '.ready == false' /run/idr-mesh-readiness/cache-a/status.json")
            gamma.start()

        with subtest("six fresh members form three shards"):
            for machine, shard in instances():
                wait_ready(machine, shard, 240)
            placed()
            info = admin(alpha, "CLUSTER INFO", service="cache-a")
            assert "cluster_slots_assigned:16384" in info and "cluster_known_nodes:6" in info and "cluster_size:3" in info, info
            alpha.succeed(f"idr-valkey-cli cache-a --cluster check {client['host']}:{client['port']}")
            for machine, shard in instances():
                exported(machine, shard)
            assert "idr-metrics" not in admin(alpha, "ACL LOG", service="cache-a"), "Valkey refused the exporter a command."
            beta.wait_for_unit("shop.service")

        with subtest("a restart of a primary hands its shard over and takes it back without losing a write"):
            write("handover:", 25)
            beta.sleep(5)
            alpha.succeed("systemctl restart cache-a.service")
            wait_ready(alpha, "a")
            alpha.wait_until_succeeds("journalctl -u cache-a-join.service --grep 'Taking the shard.s primary role back'", timeout=60)
            placed()
            kept("handover:", written("handover:"))

        with subtest("a machine is lost, its shard fails over, and it returns as the shard's primary"):
            write("crash:", 25)
            beta.sleep(5)
            slots = "/var/lib/idr-mesh-agent/cache-{b,c}/instance-id"
            before = gamma.succeed(f"cat {slots}")
            gamma.succeed(f"rm {slots}")
            crash(gamma, "cache-b", "cache-c")
            down.add("gamma")
            alpha.wait_until_succeeds("idr-valkey-cli cache-c --raw INFO replication | grep -qx 'role:master.*'", timeout=60)
            alpha.wait_until_succeeds("idr-valkey-cli cache-a --raw CLUSTER INFO | grep -q cluster_state:ok", timeout=60)
            keys = written("crash:")
            kept("crash:", keys[-20:])
            down.remove("gamma")
            gamma.start()
            for shard in ["c", "b"]:
                wait_ready(gamma, shard, 180)
            assert gamma.succeed(f"cat {slots}") != before
            placed()
            assert role(alpha, "c") == "slave"
            exported(gamma, "c")

        with subtest("a member that lost its data joins under a new node ID, and the members forget the former"):
            former = admin(alpha, "CLUSTER MYID", service="cache-c").strip()
            alpha.succeed("systemctl kill --signal=KILL cache-c.service && rm -rf /srv/cache-c/data/*")
            # The readiness file may still describe the killed process.
            alpha.wait_until_succeeds(f"node=$(idr-valkey-cli cache-c --raw CLUSTER MYID) && test -n \"$node\" && test \"$node\" != {former}", timeout=180)
            wait_ready(alpha, "c", 180)
            assert role(alpha, "c") == "slave"
            for machine, shard in instances():
                machine.wait_until_succeeds(f"! idr-valkey-cli cache-{shard} --raw CLUSTER NODES | grep -q {former}", timeout=60)
      '';
    });
  };
}
