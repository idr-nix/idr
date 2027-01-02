top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.etcd-cluster = pkgs.testers.runNixOSTest {
      imports = [
        (lib.modules.importApply ./fixture.nix {
          inherit top;
          apart = ["beta" "gamma"];
        })
      ];
      name = "etcd-cluster";
      defaults = {pkgs, ...}: {environment.systemPackages = [pkgs.curl];};
      nodes =
        (lib.genAttrs ["alpha" "beta" "gamma"] (name: {
          config,
          extendModules,
          ...
        }: {
          imports =
            lib.optional (name == "gamma") {
              virtualisation.writableStore = true;
              specialisation.join.configuration.system.services."idr-etcd-main@gamma".idr.etcd.initialClusterState = "existing";
            }
            # As local VMs of one workspace, which is where these two find each other.
            ++ lib.optional (name != "alpha") {
              virtualisation.credentials."idr.workspace-id" = {
                mechanism = "fw_cfg";
                text = "12ab34cd";
              };
              idr.connectivity.workspaceAddress = "fd42:8844:1234:0:0:0:0:${lib.toLower (lib.toHexString (lib.stringLength name * 2))}";
              networking.interfaces.eth1.ipv6.addresses = [
                {
                  address = "fd42:8844:1234:12ab:34cd::${lib.toLower (lib.toHexString (lib.stringLength name * 2))}";
                  prefixLength = 48;
                }
              ];
            };
          system.build.misnamedPeer = (extendModules {modules = [{system.services.second.idr.etcd.peers.gama = {};}];}).config.assertions;
          idr.network.wireguardMTU.enable = true;
          system.services."idr-etcd-main@${name}".idr.etcd = {
            allowedIPs = lib.mkForce ["192.168.1.0/30" "2001:db8:1::/126"];
            autoCompactionRetention = "5s";
          };
          system.services.second = {
            imports = [top.self.modules.service.etcd];
            idr.dataDirs.default.path = "/p1/etcd-test-${name}/store";
            idr.etcd = {
              mode = "host";
              inherit name;
              cluster = "test";
              cert = config.idr.secrets."${name}-cert";
              certKey = config.idr.secrets."${name}-cert-key";
              clusterToken = "public-documentation-test";
              # A named coordinator must not turn bootstrap into a join.
              membershipCoordinator = "alpha";
              publicHostname = "etcd-${name}.example.test";
              publicPort = 2381;
              allowedIPs = ["192.168.1.0/24"];
              peers = lib.genAttrs (lib.filter (peer: peer != name) ["alpha" "beta" "gamma"]) (_: {});
              settings = {
                heartbeat-interval = 150;
                # etcd reads no peer certificates on the members' private network.
                peer-trusted-ca-file.path = ./fixtures/ca.pem;
              };
            };
          };
          virtualisation.emptyDiskImages = [
            {
              size = 256;
              driveConfig.deviceExtraOpts.serial = "etcd-test-data";
            }
          ];
          virtualisation.fileSystems."/p1/etcd-test-${name}" = {
            device = "/dev/disk/by-id/virtio-etcd-test-data";
            fsType = "ext4";
            # Only the member's bind pulls in this parent filesystem.
            options = ["noauto"];
            autoFormat = true;
          };
        }))
        // {
          outsider = {nodes, ...}: {
            assertions = [
              {
                assertion = map (a: lib.hasInfix "lists gama in etcdPeers.test" a.message) (lib.filter (a: !a.assertion) nodes.beta.system.build.misnamedPeer) == [true];
                message = "etcd must refuse only the peer that no host in idr.etcd.privateNetwork.peers lists.";
              }
            ];
            networking.interfaces.eth1.ipv6.addresses = [
              {
                address = "2001:db8:1::4";
                prefixLength = 64;
              }
            ];
          };
        };
      testScript = {nodes, ...}: let
        psk = machine: nodes.${machine}.idr.secrets.alpha-beta-psk;
        peerCA = nodes.alpha.system.services.second.idr.etcd.settings.peer-trusted-ca-file;
      in ''
        import json
        import urllib.parse
        from concurrent.futures import ThreadPoolExecutor

        with subtest("Both local members start before their peers"):
            gamma.start()
            gamma.wait_for_unit("multi-user.target", timeout=90)
            gamma.succeed("/run/current-system/bin/switch-to-configuration test", timeout=60)
            for unit, port in (("idr-etcd-main@gamma", 2379), ("second", 2381)):
                gamma.succeed(f"test $(systemctl show {unit} -P SubState) = running")
                gamma.fail(f"ETCDCTL_ENDPOINTS=https://etcd-gamma.example.test:{port} etcdctl endpoint health")
        start_all()
        members = {"alpha": alpha, "beta": beta, "gamma": gamma}
        test_client = "ETCDCTL_ENDPOINTS=https://etcd-alpha.example.test:2381 etcdctl "
        for name, machine in members.items():
            machine.wait_for_unit(f"idr-etcd-main@{name}.service")
            machine.wait_for_unit("second.service")
        alpha.wait_until_succeeds("etcdctl endpoint health --cluster")
        alpha.wait_until_succeeds(test_client + "endpoint health --cluster")

        with subtest("a member takes etcd's own options, and a file as the path of its secret"):
            unit = "second.service"
            environment = alpha.succeed(f"systemctl show --property Environment {unit}")
            assert "ETCD_HEARTBEAT_INTERVAL=150" in environment, environment
            assert "ETCD_PEER_TRUSTED_CA_FILE=${toString peerCA.path}" in environment, environment
            assert "${peerCA.group}" in alpha.succeed(f"systemctl show --property SupplementaryGroups {unit}")

        with subtest("bootstrap three HTTPS members connected through WireGuard"):
            listing = json.loads(alpha.succeed("etcdctl member list --write-out=json"))["members"]
            assert len(listing) == 3
            assert {member["name"] for member in listing} == set(members)
            for name, machine in members.items():
                assert machine.succeed("systemctl show systemd-networkd --property=NRestarts --value").strip() == "0"
                # Quorum health can precede the last pair's WireGuard handshake.
                machine.wait_until_succeeds(
                    "wg show idr-etcd-wg latest-handshakes | "
                    "awk '$2 > 0 { ready++ } END { exit !(NR == 2 && ready == 2) }'",
                    timeout=60,
                )
                handshakes = machine.succeed("wg show idr-etcd-wg latest-handshakes").splitlines()
                assert len(handshakes) == 2
                assert all(int(line.split()[1]) > 0 for line in handshakes)
                machine.succeed(f"mountpoint /p1/etcd-{name}")
                machine.succeed(f"mountpoint /var/lib/private/idr-etcd-main@{name}")
            alpha.succeed("etcdctl put /application/persistent before-reboot")
            for name, machine in members.items():
                assert machine.succeed(
                    f"ETCDCTL_ENDPOINTS=https://etcd-{name}.example.test:2379 etcdctl "
                    "get /application/persistent --print-value-only"
                ).strip() == "before-reboot"

        with subtest("members that get no answer at each other's address meet as VMs of one workspace"):
            found = lambda machine: "[${nodes.alpha.idr.connectivity.ipv6Prefix}:" in machine.succeed("wg show idr-etcd-wg endpoints")
            assert found(beta) and found(gamma)
            # Connectivity lists no host while it starts, and the tunnel still answers.
            beta.succeed("systemctl restart idr-connectivity.service && sleep 10")
            assert found(beta)

        with subtest("isolate clusters with the same member names on one WireGuard interface"):
            for name, machine in members.items():
                for unit, cluster in [(f"idr-etcd-main@{name}", "main"), ("second", "test")]:
                    pid = machine.succeed(f"systemctl show {unit} -p MainPID --value").strip()
                    machine.succeed(f"test /proc/{pid}/ns/net -ef /run/netns/idr-etcd-{cluster}@{name}")
                    machine.fail(f"test /proc/{pid}/ns/net -ef /proc/1/ns/net")
            test_listing = json.loads(alpha.succeed(test_client + "member list --write-out=json"))["members"]
            assert {member["name"] for member in test_listing} == set(members)
            assert not {
                url for member in listing for url in member["peerURLs"]
            } & {url for member in test_listing for url in member["peerURLs"]}
            alpha.succeed(test_client + "put /application/persistent second-cluster")
            for name, machine in members.items():
                assert machine.succeed("wg show interfaces").strip() == "idr-etcd-wg"
                machine.succeed(f"mountpoint /p1/etcd-test-{name}")
                machine.succeed("mountpoint /var/lib/private/second")
                machine.succeed(f"test /p1/etcd-test-{name}/store/data/member -ef /var/lib/private/second/member")
                for port, expected in [(2379, "before-reboot"), (2381, "second-cluster")]:
                    assert machine.succeed(
                        f"ETCDCTL_ENDPOINTS=https://etcd-{name}.example.test:{port} etcdctl "
                        "get /application/persistent --print-value-only"
                    ).strip() == expected

        with subtest("adapt both clusters to one smaller path and keep their source addresses"):
            def verify_routes(peer, expected):
                for cluster in (listing, test_listing):
                    hosts = {m["name"]: urllib.parse.urlsplit(m["peerURLs"][0]).hostname for m in cluster}
                    lookup = f"ip -j -6 route get {hosts[peer]}"
                    alpha.wait_until_succeeds(
                        f"({lookup}; ip -j link show dev idr-etcd-wg) | "
                        f"jq -es '(.[0][0].metrics[0].mtu // .[1][0].mtu) == {expected}'",
                        timeout=45,
                    )
                    assert json.loads(alpha.succeed(lookup))[0]["prefsrc"] == hosts["alpha"]

            verify_routes("gamma", 1420)
            alpha.succeed("ip -6 route add 2001:db8:1::3/128 dev eth1 mtu 1400")
            verify_routes("gamma", 1320)
            verify_routes("beta", 1440)
            alpha.succeed("head -c 32768 /dev/zero | etcdctl put /application/mtu", test_client + "endpoint health --cluster")
            for machine in (beta, gamma):
                machine.wait_until_succeeds(
                    "test $(etcdctl get /application/mtu --consistency=s --print-value-only | wc -c) -eq 32769",
                    timeout=30,
                )
            alpha.succeed("ip -6 route del 2001:db8:1::3/128 dev eth1")
            verify_routes("gamma", 1420)
            verify_routes("beta", 1440)

        with subtest("starting a member mounts the filesystem containing its data"):
            alpha.succeed("systemctl stop /p1/etcd-test-alpha")
            alpha.fail("systemctl is-active second.service")
            alpha.fail("mountpoint /var/lib/private/second")
            alpha.succeed("systemctl start second.service")
            alpha.succeed("mountpoint /p1/etcd-test-alpha", "test /p1/etcd-test-alpha/store/data/member -ef /var/lib/private/second/member")
            assert alpha.wait_until_succeeds(test_client + "get /application/persistent --print-value-only").strip() == "second-cluster"

        with subtest("automatically compact old revisions while retaining current values"):
            original = json.loads(alpha.succeed("etcdctl put /application/compaction old --write-out=json"))
            revision = original["header"]["revision"]
            alpha.succeed("etcdctl put /application/compaction current")
            alpha.wait_until_succeeds(
                f"(etcdctl get /application/compaction --rev={revision} 2>&1 || true) "
                '| grep -F "etcdserver: mvcc: required revision has been compacted"',
                timeout=30,
            )
            for name, machine in members.items():
                assert machine.succeed(
                    f"ETCDCTL_ENDPOINTS=https://etcd-{name}.example.test:2379 etcdctl "
                    "get /application/compaction --print-value-only"
                ).strip() == "current"

        with subtest("allow configured IPv4 and IPv6 clients and refuse clients outside allowedIPs"):
            outsider.wait_for_unit("multi-user.target")
            https = "curl --fail --silent --show-error --max-time 3 --cacert $ETCDCTL_CACERT "
            for name, suffix in [("alpha", "1"), ("gamma", "3")]:
                outsider.wait_until_succeeds(f"ping -c 1 192.168.1.{suffix}")
                outsider.wait_until_succeeds(f"ping -6 -c 1 2001:db8:1::{suffix}")
                url = f"https://etcd-{name}.example.test:2379/health"
                ipv4 = f"--resolve 'etcd-{name}.example.test:2379:192.168.1.{suffix}' "
                ipv6 = f"--resolve 'etcd-{name}.example.test:2379:[2001:db8:1::{suffix}]' "
                beta.succeed(https + ipv4 + url, https + ipv6 + url)
                outsider.fail(https + ipv4 + url, https + ipv6 + url)

        with subtest("continue writing after losing the elected leader"):
            status = json.loads(alpha.succeed("etcdctl endpoint status --write-out=json"))
            leader_id = status[0]["Status"]["leader"]
            leader_name = next(member["name"] for member in listing if member["ID"] == leader_id)
            leader = members[leader_name]
            survivors = [(name, machine) for name, machine in members.items() if name != leader_name]
            leader.shutdown()
            endpoint = f"ETCDCTL_ENDPOINTS=https://etcd-{survivors[0][0]}.example.test:2379"
            client = survivors[0][1]
            client.wait_until_succeeds(f"{endpoint} etcdctl put /application/quorum leader-replaced")
            assert client.succeed(
                f"{endpoint} etcdctl get /application/persistent --print-value-only"
            ).strip() == "before-reboot"
            leader.start()
            leader.wait_for_unit(f"idr-etcd-main@{leader_name}.service")
            leader.wait_until_succeeds("etcdctl endpoint health --cluster")
            assert leader.succeed(
                f"ETCDCTL_ENDPOINTS=https://etcd-{leader_name}.example.test:2379 etcdctl "
                "get /application/quorum --print-value-only"
            ).strip() == "leader-replaced"

        with subtest("retain committed data when all members restart"):
            # Stop independent VMs together, then wait for every member to be
            # powered off before starting the cluster again.
            with ThreadPoolExecutor(max_workers=len(members)) as executor:
                shutdowns = [executor.submit(machine.shutdown) for machine in members.values()]
                for shutdown in shutdowns:
                    shutdown.result()
            start_all()
            for name, machine in members.items():
                machine.wait_for_unit(f"idr-etcd-main@{name}.service")
                machine.wait_for_unit("second.service")
            alpha.wait_until_succeeds("etcdctl endpoint health --cluster")
            alpha.wait_until_succeeds(test_client + "endpoint health --cluster")
            assert alpha.succeed("etcdctl get /application/persistent --print-value-only").strip() == "before-reboot"
            assert alpha.succeed("etcdctl get /application/quorum --print-value-only").strip() == "leader-replaced"
            assert alpha.succeed(test_client + "get /application/persistent --print-value-only").strip() == "second-cluster"

        with subtest("replace a member with an empty data directory and join the existing cluster"):
            admin = "ETCDCTL_ENDPOINTS=https://etcd-alpha.example.test:2379 etcdctl "
            listing = json.loads(alpha.succeed(admin + "member list --write-out=json"))
            cluster_id = listing["header"]["cluster_id"]
            removed = next(member for member in listing["members"] if member["name"] == "gamma")
            gamma.succeed("systemctl stop idr-etcd-main@gamma.service")
            # A process holding the stopped member's peer port would receive raft traffic.
            peer = urllib.parse.urlsplit(removed["peerURLs"][0]).netloc
            status, output = gamma.execute(
                "timeout 10 setpriv --reuid=65534 --regid=65534 --clear-groups "
                f"systemd-socket-activate --listen='{peer}' true 2>&1"
            )
            assert status != 0 and "Permission denied" in output, output
            alpha.wait_until_succeeds(admin + "endpoint health")
            alpha.succeed(admin + f"member remove {removed['ID']:x}")
            gamma.succeed("rm -rf /p1/etcd-gamma/data/member")
            # After reboot, endpoint health can pass before the remaining
            # voters have been connected for etcd's full HealthInterval.
            added = json.loads(alpha.wait_until_succeeds(
                admin + f"member add gamma --peer-urls='{removed['peerURLs'][0]}' --learner --write-out=json",
                timeout=30,
            ))
            replacement_id = added["member"]["ID"]
            assert replacement_id != removed["ID"]
            assert added["header"]["cluster_id"] == cluster_id
            gamma.succeed("/run/current-system/specialisation/join/bin/switch-to-configuration test", timeout=180)
            gamma.wait_for_unit("idr-etcd-main@gamma.service")
            alpha.wait_until_succeeds(admin + f"member promote {replacement_id:x}")
            alpha.wait_until_succeeds(admin + "endpoint health --cluster")
            listing = json.loads(alpha.succeed(admin + "member list --write-out=json"))
            assert listing["header"]["cluster_id"] == cluster_id
            assert {member["name"] for member in listing["members"]} == set(members)
            assert next(member["ID"] for member in listing["members"] if member["name"] == "gamma") == replacement_id
            assert not any(member.get("isLearner", False) for member in listing["members"])
            assert gamma.succeed(
                "ETCDCTL_ENDPOINTS=https://etcd-gamma.example.test:2379 etcdctl "
                "get /application/persistent --print-value-only"
            ).strip() == "before-reboot"
            alpha.succeed(admin + "put /application/replacement after-replacement")
            for name, machine in members.items():
                assert machine.succeed(
                    f"ETCDCTL_ENDPOINTS=https://etcd-{name}.example.test:2379 etcdctl "
                    "get /application/replacement --print-value-only"
                ).strip() == "after-replacement"

        with subtest("a new private network PSK applies without restarting networkd"):
            networkd = {
                name: machine.succeed("systemctl show systemd-networkd --property=InvocationID --value")
                for name, machine in members.items()
            }
            key = alpha.succeed("wg genpsk").strip()
            for name, machine in [("alpha", alpha), ("beta", beta)]:
                path = {"alpha": "${(psk "alpha").path}", "beta": "${(psk "beta").path}"}[name]
                # A deployment that changes the key restarts the unit that applies it.
                machine.succeed(f"printf %s {key} > \"$(readlink -f {path})\"", "systemctl restart idr-etcd-wg-keys.service")
            for machine in [alpha, beta]:
                machine.wait_until_succeeds(f"wg show idr-etcd-wg preshared-keys | grep -q {key}", timeout=30)
            for name, machine in members.items():
                assert machine.succeed("systemctl show systemd-networkd --property=InvocationID --value") == networkd[name]
            alpha.wait_until_succeeds("etcdctl endpoint health --cluster")
      '';
    };
  };
}
