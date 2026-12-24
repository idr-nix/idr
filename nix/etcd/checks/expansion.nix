top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.etcd-expansion = pkgs.testers.runNixOSTest {
      imports = [(lib.modules.importApply ./auth-fixture.nix {inherit top;})];
      name = "etcd-expansion";
      nodes =
        {
          alpha = {
            virtualisation.writableStore = true;
            idr.network.physical.enable = true;
            system.services."idr-etcd-main@alpha".idr.etcd.peers = lib.mkForce {};
            idr.etcd.clusters.main.rbac.endpoints = lib.mkForce [{domain = "etcd-alpha.example.test";}];
            specialisation.previous.configuration.system.services."idr-etcd-main@alpha".idr.etcd = {
              name = lib.mkForce "previous";
              membershipCoordinator = lib.mkForce "previous";
              initialClusterState = lib.mkForce "existing";
            };
            specialisation.expand.configuration.system.services."idr-etcd-main@alpha".idr.etcd = {
              peers = lib.mkOverride 40 {
                beta = {};
                gamma = {};
              };
              membershipCoordinator = "alpha";
              initialClusterState = "existing";
            };
          };
        }
        // lib.genAttrs ["beta" "gamma"] (name: {
          system.services."idr-etcd-main@${name}".idr.etcd = {
            membershipCoordinator = "alpha";
            initialClusterState = "existing";
          };
          # Hold the first learner's promotion until the other host has
          # finished local startup while waiting for its turn.
          systemd.services."idr-etcd-main@${name}-promote".serviceConfig.ExecCondition = "${lib.getExe' pkgs.coreutils "test"} -e /run/allow-promotion";
        });
      testScript = ''
        import json
        from datetime import timedelta

        admin = "ip netns exec physical env ETCDCTL_ENDPOINTS=https://etcd-alpha.example.test:2379 etcdctl --user=root:public-test-root "
        client = "ETCDCTL_ENDPOINTS=https://etcd-gamma.example.test:2379 etcdctl --user=application:public-test-application "
        alpha.start()
        alpha.wait_for_unit("idr-etcd-rbac-main.service")
        pid = alpha.succeed("systemctl show idr-etcd-main@alpha -p MainPID --value").strip()
        alpha.succeed(f"test /proc/{pid}/ns/net -ef /run/netns/idr-etcd-main@alpha")
        alpha.fail(f"test /proc/{pid}/ns/net -ef /run/netns/physical")
        alpha.fail("ip -n idr-etcd-main@alpha link show idr-etcd-wg")
        alpha.succeed("ip -n physical link show idr-etcd-wg")
        assert alpha.succeed("systemctl show idr-etcd-wg-keys.service -p NRestarts --value").strip() == "0"
        first = json.loads(alpha.succeed(admin + "member list -w json"))
        assert len(first["members"]) == 1
        alpha.succeed(admin + "put /application/item retained")

        def admission_listener():
            listeners = alpha.succeed("ip netns exec physical ss -6Hltn 'sport = :1022'").splitlines()
            assert len(listeners) == 1, listeners
            return listeners[0].split()[3]

        with subtest("two concurrent starts across a coordinator rename"):
            alpha.succeed("/run/booted-system/specialisation/previous/bin/switch-to-configuration test", timeout=timedelta(seconds=120))
            previous = admission_listener()
            beta.start()
            gamma.start()
            for vm in (beta, gamma):
                vm.wait_for_unit("idr-etcd-wg-keys.service")
            alpha.succeed("/run/booted-system/specialisation/expand/bin/switch-to-configuration test", timeout=timedelta(seconds=120))
            assert admission_listener() != previous
            beta.wait_for_unit("idr-etcd-main@beta.service", timeout=timedelta(seconds=90))
            gamma.wait_for_unit("idr-etcd-main@gamma.service", timeout=timedelta(seconds=90))
            joining = json.loads(alpha.succeed(admin + "member list -w json"))["members"]
            assert len(joining) == 2 and sum(bool(m.get("isLearner")) for m in joining) == 1, joining
            for name, member in (("beta", beta), ("gamma", gamma)):
                member.succeed("touch /run/allow-promotion", f"systemctl start idr-etcd-main@{name}-promote")
            alpha.wait_until_succeeds(admin + "member list -w json | jq -e '[.members[] | select(.isLearner | not)] | length == 3'", timeout=90)
            live = json.loads(alpha.succeed(admin + "member list -w json"))
            assert live["header"]["cluster_id"] == first["header"]["cluster_id"]
            assert {m["name"] for m in live["members"]} == {"alpha", "beta", "gamma"}
            assert not any(m.get("isLearner", False) for m in live["members"])
            assert gamma.wait_until_succeeds(client + "get /application/item --print-value-only", timeout=30).strip() == "retained"

        with subtest("a lost promotion reply is safe to retry"):
            beta_id = next(m["ID"] for m in live["members"] if m["name"] == "beta")
            marker = json.dumps(dict(version=1, cluster=format(live["header"]["cluster_id"], "x"), id=format(beta_id, "x")))
            beta.succeed("systemctl stop idr-etcd-main@beta.service")
            beta.succeed(f"echo '{marker}' > /p1/etcd-beta/data/idr-learner.json")
            beta.succeed("systemctl start idr-etcd-main@beta.service")
            beta.wait_until_succeeds("test ! -e /p1/etcd-beta/data/idr-learner.json", timeout=60)
            after = json.loads(alpha.succeed(admin + "member list -w json"))
            assert {m["ID"] for m in after["members"]} == {m["ID"] for m in live["members"]}

        with subtest("voters can restart without the coordinator"):
            alpha.shutdown()
            beta.succeed("systemctl restart idr-etcd-main@beta.service", timeout=timedelta(seconds=60))
            gamma.wait_until_succeeds(client + "put /application/item recovered")
            assert beta.wait_until_succeeds(client.replace("etcd-gamma", "etcd-beta") + "get /application/item --print-value-only", timeout=30).strip() == "recovered"
      '';
    };
  };
}
