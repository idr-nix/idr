top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.etcd-mesh = pkgs.testers.runNixOSTest ({
      meshFixture,
      nodes,
      ...
    }: let
      id = "aaaaaaaaaaaa";
      automaticId = "cccccccccccc";
      client = "bbbbbbbbbbbb";
      members = lib.attrNames meshFixture.instances;
      psk = {
        exec = "printf %s ${meshFixture.psk}";
        secrets = {};
      };
      automatic = unit: {
        imports = [top.self.modules.service.etcd];
        idr.dataDirs.default.path = "/srv/${unit}";
        idr.mesh = {
          id = automaticId;
          peers.${automaticId} = {inherit psk;};
          peers.${client} = {
            inherit psk;
            inbound.etcd = {
              proto = "tcp";
              port = 2379;
            };
          };
        };
        idr.etcd = {
          mode = "mesh";
          initialMembers = 3;
          clusterToken = "automatic-mesh-test";
          membership.password.exec = "printf public-test-password";
        };
        systemd.service.wantedBy = lib.mkOverride 900 [];
      };
    in {
      imports = [
        (lib.modules.importApply ../../mesh/checks/fixture.nix {
          inherit top;
          gamma = true;
        })
      ];
      name = "etcd-mesh";
      nodes = lib.mkMerge [
        (lib.genAttrs members (name: {
          system.services.auto = automatic "auto";
          system.services.extra = automatic "extra";
          system.services.store = {
            imports = [top.self.modules.service.etcd];
            idr.dataDirs.default.path = "/srv/store";
            idr.mesh = {
              inherit id;
              instanceName = name;
              peers.${id} = {inherit psk;};
              peers.${client} = {
                inherit psk;
                inbound.etcd = {
                  proto = "tcp";
                  port = 2379;
                };
              };
            };
            idr.etcd = {
              mode = "mesh";
              inherit members;
              clusterToken = "mesh-test";
              initialClusterState = "new";
              settings.heartbeat-interval = 150;
              settings.election-timeout = 1500;
            };
          };
        }))
        {
          alpha.system.services.auto.systemd.service.wantedBy = lib.mkOverride 800 ["multi-user.target"];
          alpha.specialisation.changed.configuration.system.services.store.idr.etcd.settings.snapshot-count = 20000;
          alpha.system.services.reader = {
            imports = [
              top.self.modules.service.mesh
              nodes.beta.system.services.store.idr.mesh.peers.${client}.module
              nodes.beta.system.services.auto.idr.mesh.peers.${client}.module
            ];
            idr.mesh.id = client;
            process.argv = [(lib.getExe' pkgs.coreutils "sleep") "infinity"];
            systemd.service.serviceConfig.DynamicUser = true;
          };
        }
      ];
      testScript = ''
        ${meshFixture.script}
        def ctl(name, command):
            return inside(f"etcdctl --endpoints=http://{name}.${id}.mesh:2379 --command-timeout=4s {command}", "reader")

        def healthy():
            for name in members:
                alpha.wait_until_succeeds(ctl(name, "endpoint health"), timeout=90)
            alpha.wait_until_succeeds(ctl("alpha", "endpoint health --cluster"), timeout=90)
            return json.loads(alpha.succeed(ctl("alpha", "member list -w json")))["members"]

        def address():
            return alpha.succeed(inside("getent hosts beta.${id}.mesh", "reader")).split()[0]

        def automatic(command, name="", auth=True):
            host = (name + "." if name else "") + "${automaticId}.mesh"
            login = "--user=root:public-test-password" if auth else ""
            return inside(f"etcdctl --endpoints=http://{host}:2379 --command-timeout=5s {login} {command}", "reader")

        def identity(machine, unit):
            return json.loads(machine.succeed(f"cat /srv/{unit}/instance-name.json"))["state"]

        def voting(group, auth=True):
            for machine, unit in group:
                machine.wait_for_unit(f"{unit}.service", timeout=90)
            for machine, unit in group:
                machine.wait_until_succeeds(f"jq -e .ready {report(unit)}", timeout=90)
            alpha.wait_until_succeeds(automatic("endpoint health --cluster", auth=auth), timeout=90)
            listing = json.loads(alpha.succeed(automatic("member list --hex -w json", auth=auth)))
            voters = listing["members"]
            names = {identity(m, u) for m, u in group}
            assert {m["name"] for m in voters} == names and len(names) == len(group), voters
            for member in voters:
                assert not member.get("isLearner", False), member
                assert member["peerURLs"] == [f"http://{member['name']}.${automaticId}.mesh:2380"]
            return listing["header"]["cluster_id"], voters

        def report(unit):
            return f"/run/idr-mesh-readiness/{unit}/status.json"

        def waiting(machine, unit):
            machine.wait_for_unit(f"{unit}.service", timeout=90)
            machine.succeed(f"test $(systemctl show {unit} -P SubState) = running")
            machine.wait_until_succeeds(f"jq -e '.ready == false' {report(unit)}", timeout=30)

        with subtest("a switch replaces a member that waits for its quorum"):
            alpha.start()
            alpha.wait_for_unit("multi-user.target", timeout=180)
            before = alpha.succeed("systemctl show store auto -P InvocationID").split()
            alpha.succeed("/run/booted-system/specialisation/changed/bin/switch-to-configuration test", timeout=90)
            after = alpha.succeed("systemctl show store auto -P InvocationID").split()
            assert before[0] != after[0] and before[1] == after[1], (before, after)
            for unit in ("store", "auto"):
                waiting(alpha, unit)

        start_all()
        alpha.wait_for_unit("reader.service")
        initial = [(m, "auto") for m in members.values()]
        registry = "/var/lib/idr-mesh/shared/auto/*/values/${automaticId}/etcd-members.json"
        with subtest("two identical roles wait for the third before bootstrapping"):
            for machine in (alpha, beta):
                machine.succeed("systemctl start --no-block auto.service")
            alpha.wait_until_succeeds(f"jq -e '.value.members | length == 2' {registry}", timeout=90)
            for machine in (alpha, beta):
                waiting(machine, "auto")
                machine.fail("test -d /srv/auto/data/member")
            gamma.succeed("systemctl start --no-block auto.service")
            cluster, founders = voting(initial, auth=False)
            for machine in members.values():
                machine.wait_until_succeeds("jq -e .joined /srv/auto/etcd-member.json", timeout=30)
            for command in ["put sample first", "user add root --new-user-password=public-test-password",
                            "user grant-role root root", "auth enable"]:
                alpha.succeed(automatic(command, auth=False))
            alpha.fail(automatic("get sample", auth=False))

        with subtest("three named members form one cluster"):
            original = healthy()
            assert {m["name"] for m in original} == set(members), original
            for machine in members.values():
                machine.wait_until_succeeds(f"jq -e .ready {report('store')}", timeout=30)
            alpha.succeed(ctl("gamma", "put key first"))
            assert alpha.succeed(ctl("beta", "get key --print-value-only")).strip() == "first"

        with subtest("a running member changes address and catches up"):
            old = address()
            invocation = "systemctl show store.service -p InvocationID --value"
            before = {name: machine.succeed(invocation) for name, machine in members.items()}
            previous = beta.succeed("cat /var/lib/idr-mesh-agent/auto/instance-id")
            beta.succeed("systemctl stop idr-mesh-agent", "rm /var/lib/idr-mesh-agent/{store,auto}/instance-id", "systemctl start idr-mesh-agent")
            wait_registered(beta, "store")
            alpha.wait_until_succeeds(inside(f"getent hosts beta.${id}.mesh | grep -vF {old}", "reader"), timeout=60)
            assert address() != old
            alpha.wait_until_succeeds(ctl("alpha", "put key second"), timeout=60)
            alpha.wait_until_succeeds(ctl("beta", "get key --print-value-only") + " | grep -x second", timeout=60)
            # DNS can change while the old invocation is still serving.
            beta.wait_until_succeeds(f"test $({invocation}) != {before['beta'].strip()}", timeout=60)
            beta.wait_for_unit("store.service")
            assert [name for name, machine in members.items() if machine.succeed(invocation) != before[name]] == ["beta"]
            wait_registered(beta, "auto")
            assert beta.succeed("cat /var/lib/idr-mesh-agent/auto/instance-id") != previous
            assert voting(initial) == (cluster, founders)

        with subtest("the named cluster keeps quorum with one stopped member"):
            gamma.succeed("systemctl stop store")
            alpha.wait_until_succeeds(ctl("beta", "put key final"))
            for machine in (alpha, beta):
                machine.succeed("systemctl stop --no-block store")

        additions = [(alpha, "extra"), (beta, "extra")]
        group = initial + additions
        with subtest("concurrent additions catch up and become voters with authentication enabled"):
            for machine, unit in additions:
                machine.succeed(f"systemctl start --no-block {unit}")
            expanded = voting(group)
            assert expanded[0] == cluster and all(m in expanded[1] for m in founders)
            for machine, unit in additions:
                assert alpha.succeed(automatic("get sample --print-value-only", identity(machine, unit))).strip() == "first"
            alpha.succeed(automatic("put sample kept"))

        with subtest("both clusters recover after losing the mesh roster and stopping all members"):
            assert alpha.succeed(f"{admin}del {scope}${automaticId}/shared/etcd-members").strip() == "1"
            for machine, unit in group:
                machine.wait_until_succeeds(f"test ! -e {registry.replace('/auto/', f'/{unit}/')}", timeout=60)
            for machine, unit in group:
                machine.succeed(f"systemctl stop --no-block {unit}")
            for machine in members.values():
                machine.wait_until_succeeds("test $(systemctl show store -P ActiveState) = inactive", timeout=100)
            for machine in members.values():
                machine.succeed("systemctl start --no-block store")
            assert healthy() == original
            assert alpha.succeed(ctl("gamma", "get key --print-value-only")).strip() == "final"

            for machine, unit in group:
                machine.wait_until_succeeds(f"test $(systemctl show {unit} -P ActiveState) = inactive", timeout=100)
            gamma.succeed("systemctl start --no-block extra")
            gamma.wait_until_succeeds(f"jq -e '.value.members | length == 1' {registry.replace('/auto/', '/extra/')}", timeout=60)
            waiting(gamma, "extra")
            gamma.fail("test -d /srv/extra/data/member")
            gamma.succeed("systemctl stop extra")
            for machine, unit in group:
                machine.succeed(f"systemctl start --no-block {unit}")
            assert voting(group) == expanded
            alpha.wait_until_succeeds(f"jq -e '.value.members | length == 6' {registry}", timeout=60)
            assert alpha.succeed(automatic("get sample --print-value-only")).strip() == "kept"
            for machine in members.values():
                machine.fail("journalctl -b -u auto -u extra -o cat | grep -E 'too many learner members|ignored streaming request.*ID mismatch'")

        with subtest("lost storage cannot bootstrap a previously joined founder"):
            gamma.succeed("systemctl stop auto", "mv /srv/auto/data/member /srv/auto/kept", "systemctl start --no-block auto")
            gamma.wait_until_succeeds("journalctl -b -u auto -o cat | grep -F 'lost its WAL'", timeout=30)
            gamma.succeed("systemctl stop auto", "test ! -e /srv/auto/data/member", "mv /srv/auto/kept /srv/auto/data/member",
                          "systemctl start --no-block auto")
            assert voting(group) == expanded
      '';
    });
  };
}
