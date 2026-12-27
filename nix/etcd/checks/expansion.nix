top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.etcd-expansion = pkgs.testers.runNixOSTest ({etcdController, ...}: let
      keys = import "${top.inputs.nixpkgs}/nixos/tests/ssh-keys.nix" pkgs;
      project = pkgs.writeText "flake.nix" ''
        {
          outputs = {self}: {
            nixosConfigurations = {
              operator.config = {};
              server.config.idr.etcd.clusters.main.rbac = {};
            };
            deploy.nodes.server = {
              hostname = "192.168.1.2";
              sshUser = "root";
              profiles.system.sshOpts = ["-i" "/root/operator" "-oBatchMode=yes" "-oStrictHostKeyChecking=accept-new"];
            };
          };
        }
      '';
      expanded = {
        peers = lib.mkOverride 40 {
          beta = {};
          gamma = {};
        };
        initialClusterState = "existing";
      };
      follower = name: {config, ...}: let
        unit = "idr-etcd-main@${name}";
      in {
        system.services.${unit}.idr.etcd = {
          membershipCoordinator = "alpha";
          initialClusterState = "existing";
        };
        specialisation.move.configuration.system.services.${unit}.idr.etcd.membershipCoordinator = lib.mkForce "beta";
        # Hold the first learner's promotion until the other host has
        # finished local startup while waiting for its turn.
        systemd.services = lib.mkIf (config.system.services.${unit}.idr.etcd.membershipCoordinator == "alpha") {
          "${unit}-promote".serviceConfig.ExecCondition = "${lib.getExe' pkgs.coreutils "test"} -e /run/allow-promotion";
        };
      };
    in {
      imports = [
        (lib.modules.importApply ./auth-fixture.nix {
          inherit top;
          authority = true;
        })
      ];
      name = "etcd-expansion";
      defaults.virtualisation.writableStore = true;
      nodes = {
        alpha = {
          idr.network.physical.enable = true;
          system.services."idr-etcd-main@alpha".idr.etcd.peers = lib.mkForce {};
          idr.etcd.clusters.main.rbac.endpoints = lib.mkForce [{domain = "etcd-alpha.example.test";}];
          specialisation.previous.configuration.system.services."idr-etcd-main@alpha".idr.etcd = {
            name = lib.mkForce "previous";
            membershipCoordinator = lib.mkForce "previous";
            initialClusterState = lib.mkForce "existing";
          };
          specialisation.expand.configuration.system.services."idr-etcd-main@alpha".idr.etcd = expanded // {membershipCoordinator = "alpha";};
          specialisation.move.configuration = {
            system.services."idr-etcd-main@alpha".idr.etcd = expanded // {membershipCoordinator = "beta";};
            idr.etcd.clusters.main.rbac = lib.mkForce null;
          };
        };
        beta = {
          imports = [(follower "beta")];
          specialisation.move.configuration = {config, ...}: let
            authority = top.idr-lib.meshAuthority (top.idr-lib.secretFrom "signer" {
              sopsFile = ../../mesh/checks/fixtures/access.enc.json;
              generate.ssh.type = "ed25519";
            });
            grant = {
              cluster = "main";
              ipv6Prefix = "fdb4:cb46:0ef1";
              machine = "bbbbbbbbbbbb";
              user = "mesh-beta";
            };
          in {
            imports = [etcdController];
            idr.etcd.clusters.main.rbac = lib.mkMerge [
              {mesh.authority = authority;}
              (top.idr-lib.meshRbac "main" {
                beta.config.idr.mesh = {
                  enable = true;
                  etcd.main.access = {
                    inherit (grant) user;
                    password = config.idr.secrets.application-password;
                    signed = {inherit grant authority;};
                  };
                };
              })
            ];
          };
          services.openssh.enable = true;
          users.users.root.openssh.authorizedKeys.keys = [keys.snakeOilEd25519PublicKey];
        };
        gamma = {
          imports = [(follower "gamma")];
          nix.settings.experimental-features = ["nix-command" "flakes"];
          environment.systemPackages = [pkgs.gitMinimal pkgs.nushell pkgs.openssh];
          systemd.tmpfiles.rules = ["C /root/operator 0600 root root - ${keys.snakeOilEd25519PrivateKey}"];
          specialisation.tune.configuration.system.services."idr-etcd-main@gamma".idr.etcd = {
            membershipCoordinator = lib.mkForce "beta";
            settings.heartbeat-interval = 120;
          };
        };
      };
      testScript = ''
        import json
        from concurrent.futures import ThreadPoolExecutor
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
            assert "still reachable" in alpha.fail("/etc/idr-etcd/retire-main --member=gamma 2>&1")

        with subtest("a lost promotion reply is safe to retry"):
            beta_id = next(m["ID"] for m in live["members"] if m["name"] == "beta")
            marker = json.dumps(dict(version=1, cluster=format(live["header"]["cluster_id"], "x"), id=format(beta_id, "x")))
            beta.succeed("systemctl stop idr-etcd-main@beta.service")
            beta.succeed(f"echo '{marker}' > /p1/etcd-beta/data/idr-learner.json")
            beta.succeed("systemctl start idr-etcd-main@beta.service")
            beta.wait_until_succeeds("test ! -e /p1/etcd-beta/data/idr-learner.json", timeout=60)
            after = json.loads(alpha.succeed(admin + "member list -w json"))
            assert {m["ID"] for m in after["members"]} == {m["ID"] for m in live["members"]}

        members = {"alpha": alpha, "beta": beta, "gamma": gamma}

        def invocations():
            return {
                name: vm.succeed(f"systemctl show idr-etcd-main@{name} -P InvocationID").strip()
                for name, vm in members.items()
            }

        def move(vm):
            vm.succeed("/run/booted-system/specialisation/move/bin/switch-to-configuration test", timeout=timedelta(seconds=120))

        with subtest("move admission and the RBAC controller without interrupting any voter"):
            before = invocations()
            gamma.succeed("systemd-run --unit=writing --setenv=PATH --setenv=ETCDCTL_CACERT --collect sh -ec 'while ! test -e /run/done; do "
                          + client + "put /application/moving yes; sleep 0.2; done; touch /run/written'")
            gamma.wait_until_succeeds(client + "get /application/moving --print-value-only | grep -Fx yes", timeout=timedelta(seconds=15))
            with ThreadPoolExecutor(3) as executor:
                list(executor.map(move, members.values()))
            gamma.succeed("touch /run/done")
            gamma.wait_for_file("/run/written", timeout=timedelta(seconds=15))
            assert invocations() == before
            alpha.succeed("test -z \"$(ip netns exec physical ss -6Hltn 'sport = :1022')\"")
            beta.succeed("ss -6Hltn 'sport = :1022' | grep -F LISTEN")
            beta.wait_for_unit("idr-etcd-rbac-main.service")
            beta.succeed("systemctl restart idr-etcd-rbac-main.service", timeout=timedelta(seconds=60))
            assert beta.succeed("systemctl show -P SubState idr-etcd-rbac-main.service").strip() == "running"
            alpha.fail("test -e /etc/idr-etcd/retire-main")

        with subtest("retire a fenced voter through the new coordinator and rejoin on empty storage"):
            gamma.succeed("git init -q /tmp/project; cp ${project} /tmp/project/flake.nix; git -C /tmp/project add flake.nix")
            retire = "PRJ_ROOT=/tmp/project nu -n ${../../scripts}/idr-etcd-retire.nu main "
            assert "Move the membership coordinator" in gamma.fail(retire + "beta --force 2>&1")
            assert "still reachable" in gamma.fail(retire + "gamma --node server 2>&1")
            # The replacement boots a generation that still contacts alpha.
            gamma.succeed("/run/booted-system/bin/switch-to-configuration test", timeout=timedelta(seconds=120))
            gamma.succeed("systemctl stop idr-etcd-main@gamma")
            alpha.wait_until_succeeds(admin + "endpoint health", timeout=timedelta(seconds=30))
            assert "No confirmed quorum" in gamma.fail(retire + "alpha --force 2>&1")
            old = {m["name"]: m["ID"] for m in live["members"]}
            result = gamma.succeed(retire + "gamma")
            assert format(old["gamma"], "x") in result and "etcd-beta.example.test:2379 healthy" in result, result
            assert all(format(old[name], "x") in result for name in ("alpha", "beta")), result
            assert {m["name"] for m in json.loads(alpha.succeed(admin + "member list -w json"))["members"]} == {"alpha", "beta"}
            certificate = "/var/lib/idr-etcd-tls/main@gamma/served/cert.pem"
            gamma.succeed("rm -rf /p1/etcd-gamma/data/member", f"mv {certificate} {certificate}.away")
            # Asking for admission would outlast the timeout.
            assert gamma.execute("systemctl start idr-etcd-main@gamma", timeout=30)[0] == 1
            gamma.succeed(f"mv {certificate}.away {certificate}", "systemctl start --no-block idr-etcd-main@gamma")
            gamma.wait_until_succeeds("systemctl show idr-etcd-main@gamma -P SubState | grep -Fx start-post", timeout=timedelta(seconds=30))
            joining_id = invocations()["gamma"]
            move(gamma)
            alpha.wait_until_succeeds(admin + "member list -w json | jq -e '[.members[] | select(.isLearner | not)] | length == 3'", timeout=timedelta(seconds=90))
            after = json.loads(alpha.succeed(admin + "member list -w json"))
            assert after["header"]["cluster_id"] == live["header"]["cluster_id"]
            new = {m["name"]: m["ID"] for m in after["members"]}
            assert new == dict(old, gamma=new["gamma"]) and new["gamma"] != old["gamma"]
            assert gamma.wait_until_succeeds(client + "get /application/item --print-value-only", timeout=timedelta(seconds=30)).strip() == "retained"
            assert invocations() == dict(before, gamma=joining_id)

        with subtest("an etcd setting still restarts the affected member"):
            before = invocations()
            gamma.succeed("/run/booted-system/specialisation/tune/bin/switch-to-configuration test", timeout=timedelta(seconds=120))
            assert before["gamma"] != invocations()["gamma"]
            gamma.succeed("grep -azx ETCD_HEARTBEAT_INTERVAL=120 /proc/$(systemctl show idr-etcd-main@gamma -P MainPID)/environ")
            alpha.wait_until_succeeds(admin + "endpoint health --cluster", timeout=timedelta(seconds=30))

        with subtest("voters can restart without the coordinator"):
            beta.shutdown()
            alpha.succeed("systemctl restart idr-etcd-main@alpha.service", timeout=timedelta(seconds=60))
            gamma.wait_until_succeeds(client + "put /application/item recovered")
            assert alpha.wait_until_succeeds(admin + "get /application/item --print-value-only", timeout=30).strip() == "recovered"
      '';
    });
  };
}
