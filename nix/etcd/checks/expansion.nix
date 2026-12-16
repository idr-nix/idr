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
      # `move` takes no turns, as an older version of the module. `tune` also
      # changes the member's own unit.
      moving = name: moved: {
        move.configuration = {
          imports = [moved];
          system.services."idr-etcd-main@${name}" = {
            systemd.services.turn.enable = lib.mkForce false;
            idr.network.links.physical.routes.turn.enable = false;
          };
        };
        tune.configuration = {
          imports = [moved];
          system.services."idr-etcd-main@${name}".idr.etcd.settings.heartbeat-interval = 120;
        };
      };
      follower = name: {config, ...}: let
        unit = "idr-etcd-main@${name}";
      in {
        system.services.${unit}.idr.etcd = {
          membershipCoordinator = "alpha";
          initialClusterState = "existing";
        };
        specialisation = moving name {system.services.${unit}.idr.etcd.membershipCoordinator = lib.mkForce "beta";};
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
          specialisation =
            moving "alpha" {
              system.services."idr-etcd-main@alpha".idr.etcd = expanded // {membershipCoordinator = "beta";};
              idr.etcd.clusters.main.rbac = lib.mkForce null;
            }
            // {
              previous.configuration.system.services."idr-etcd-main@alpha".idr.etcd = {
                name = lib.mkForce "previous";
                membershipCoordinator = lib.mkForce "previous";
                initialClusterState = lib.mkForce "existing";
              };
              expand.configuration.system.services."idr-etcd-main@alpha".idr.etcd = expanded // {membershipCoordinator = "alpha";};
            };
        };
        beta = {
          imports = [(follower "beta")];
          specialisation = lib.genAttrs ["move" "tune"] (_: {
            configuration = {config, ...}: let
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
                      inherit (grant) user ipv6Prefix;
                      password = config.idr.secrets.application-password;
                      signed = {inherit grant authority;};
                    };
                  };
                })
              ];
            };
          });
          services.openssh.enable = true;
          users.users.root.openssh.authorizedKeys.keys = [keys.snakeOilEd25519PublicKey];
        };
        gamma = {
          imports = [(follower "gamma")];
          nix.settings.experimental-features = ["nix-command" "flakes"];
          environment.systemPackages = [pkgs.gitMinimal pkgs.nushell pkgs.openssh];
          systemd.tmpfiles.rules = ["C /root/operator 0600 root root - ${keys.snakeOilEd25519PrivateKey}"];
        };
      };
      testScript = ''
        import json
        import time
        from concurrent.futures import FIRST_COMPLETED, ThreadPoolExecutor, wait
        from datetime import datetime, timedelta, timezone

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

        def switch(vm, configuration):
            vm.succeed(f"/run/booted-system/specialisation/{configuration}/bin/switch-to-configuration test", timeout=timedelta(seconds=150))

        def switch_all(configuration):
            with ThreadPoolExecutor(3) as executor:
                list(executor.map(lambda vm: switch(vm, configuration), members.values()))

        def waits(name):
            return members[name].execute(f"journalctl -b -o cat -u idr-etcd-main@{name}-turn | grep -E '^(Waited|Restarting)'")[1].splitlines()

        with subtest("move admission and the RBAC controller without interrupting any voter"):
            before = invocations()
            gamma.succeed("systemd-run --unit=writing --setenv=PATH --setenv=ETCDCTL_CACERT --collect sh -ec 'while ! test -e /run/done; do "
                          + client + "put /application/moving yes; sleep 0.2; done; touch /run/written'")
            gamma.wait_until_succeeds(client + "get /application/moving --print-value-only | grep -Fx yes", timeout=timedelta(seconds=15))
            switch_all("move")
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
            switch(gamma, "move")
            alpha.wait_until_succeeds(admin + "member list -w json | jq -e '[.members[] | select(.isLearner | not)] | length == 3'", timeout=timedelta(seconds=90))
            after = json.loads(alpha.succeed(admin + "member list -w json"))
            assert after["header"]["cluster_id"] == live["header"]["cluster_id"]
            new = {m["name"]: m["ID"] for m in after["members"]}
            assert new == dict(old, gamma=new["gamma"]) and new["gamma"] != old["gamma"]
            assert gamma.wait_until_succeeds(client + "get /application/item --print-value-only", timeout=timedelta(seconds=30)).strip() == "retained"
            assert invocations() == dict(before, gamma=joining_id)

        with subtest("the deployment that introduces turns restarts all members by turns, in any order, without a pause in the writes"):
            before = invocations()
            earlier = {name: len(waits(name)) for name in members}
            for name, vm in members.items():
                vm.succeed("systemctl stop 'idr-etcd-turn-*.socket'", f"systemctl show idr-etcd-main@{name}-turn -P LoadState | grep -Fx masked")
            gamma.succeed("rm /run/done; systemd-run --unit=writing --setenv=PATH --setenv=ETCDCTL_CACERT --setenv=ETCDCTL_ENDPOINTS --collect sh -c '"
                          "while ! test -e /run/done; do etcdctl --dial-timeout=1s --command-timeout=1s --user=application:public-test-application "
                          "put /application/turns yes && cat /proc/uptime >> /run/writes; sleep 0.1; done; touch /run/stopped'")
            gamma.wait_for_file("/run/writes")
            # Alpha's machine gives no turns before its own deployment.
            with ThreadPoolExecutor(3) as executor:
                followers = [executor.submit(switch, vm, "tune") for vm in (beta, gamma)]
                wait(followers, return_when=FIRST_COMPLETED)
                for switched in [*followers, executor.submit(switch, alpha, "tune")]:
                    switched.result()
            written = int(gamma.succeed("wc -l < /run/writes"))
            gamma.wait_until_succeeds(f"test $(wc -l < /run/writes) -gt {written}", timeout=timedelta(seconds=30))
            gamma.succeed("touch /run/done")
            gamma.wait_for_file("/run/stopped", timeout=timedelta(seconds=15))
            after = invocations()
            assert all(before[name] != after[name] for name in members), (before, after)
            gamma.succeed("grep -azx ETCD_HEARTBEAT_INTERVAL=120 /proc/$(systemctl show idr-etcd-main@gamma -P MainPID)/environ")
            down = []
            for name, vm in members.items():
                asked = time.time()
                guest = float(vm.succeed("date +%s.%N"))
                offset = (asked + time.time()) / 2 - guest
                stamps = vm.succeed(f"systemctl show --timestamp=us+utc idr-etcd-main@{name} -p ActiveExitTimestamp -p ActiveEnterTimestamp --value")
                start, end = sorted(datetime.strptime(line, "%a %Y-%m-%d %H:%M:%S.%f UTC").replace(tzinfo=timezone.utc).timestamp() + offset for line in stamps.splitlines())
                down.append((start, end, name))
            down.sort()
            writes = [float(line.split()[0]) for line in gamma.succeed("cat /run/writes").splitlines()]
            pause = max(b - a for a, b in zip(writes, writes[1:]))
            waited = [line for name in members for line in waits(name)[earlier[name]:]]
            print(f"down: {down}, longest time without a write: {pause:.2f} s, waits: {waited}")
            assert not any(line.startswith("Restarting") for line in waited), waited
            assert all(first[1] < second[0] for first, second in zip(down, down[1:])), down
            assert pause < 5, pause

        with subtest("a member waits for one that does not return, but no longer than a minute"):
            gamma.succeed(f"mv {certificate} {certificate}.away")
            assert gamma.execute("systemctl restart idr-etcd-main@gamma")[0] == 1
            before = len(waits("beta"))
            beta.succeed("systemctl restart idr-etcd-main@beta", timeout=timedelta(seconds=90))
            [line] = waits("beta")[before:]
            seconds, reason = line.removeprefix("Restarting without a turn after ").split(" s: ")
            assert 60 <= int(seconds) < 75 and reason == "too few other members run to keep the quorum.", line
            beta.wait_until_succeeds("systemctl show idr-etcd-main@beta-turn -P SubState | grep -Fx exited", timeout=timedelta(seconds=60))

        with subtest("without a leader, a member does not wait, and voters restart without the coordinator"):
            beta.shutdown()
            before = len(waits("alpha"))
            alpha.succeed("systemctl restart idr-etcd-main@alpha.service", timeout=timedelta(seconds=60))
            assert [line.split(": ")[-1] for line in waits("alpha")[before:]] == ["the cluster has no leader."], waits("alpha")
            gamma.succeed(f"mv {certificate}.away {certificate}", "systemctl restart idr-etcd-main@gamma")
            gamma.wait_until_succeeds(client + "put /application/item recovered")
            assert alpha.wait_until_succeeds(admin + "get /application/item --print-value-only", timeout=30).strip() == "recovered"
      '';
    });
  };
}
