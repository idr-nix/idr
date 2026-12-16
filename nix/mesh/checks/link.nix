top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    otherPrefix = "fd7a:3e19:c204";
  in {
    checks.mesh-link = pkgs.testers.runNixOSTest ({
      config,
      meshFixture,
      ...
    }: let
      inherit (meshFixture) secret;
      psk = {psk = secret "psk";};
      # A second cluster in the same etcd, with a user of its own on each
      # machine.
      otherRbac = let
        derived = top.idr-lib.meshRbac "other" (lib.mapAttrs (_: machine: {config = machine;}) config.nodes);
      in
        derived // {users = lib.mapAttrs (_: user: user // {password = secret "etcd-password-other";}) derived.users;};
      service = {
        id,
        body,
        peers,
      }: {
        imports = [
          (meshFixture.mkService {
            inherit id body;
            peers = [];
          })
        ];
        idr.mesh = {
          etcd = "other";
          inherit peers;
        };
      };
    in {
      imports = [
        (lib.modules.importApply ./fixture.nix {inherit top;})
      ];
      name = "mesh-link";

      defaults = {
        idr.network.wireguardMTU.enable = true;
        systemd.tmpfiles.rules = [
          "C /run/mesh-test-secrets/etcd-password-other 0440 root root - ${pkgs.writeText "mesh-test-etcd-password" "public-test-other"}"
        ];
        idr.mesh = {
          defaultEtcd = "main";
          etcd.other = {
            ipv6Prefix = otherPrefix;
            endpoint = "http://main.etcd.internal:1023";
            password = secret "etcd-password-other";
            inherit (meshFixture) leaseTTLSeconds;
          };
        };
        specialisation.connected.configuration.idr.connectivity.enable = true;
      };

      nodes = {
        # app, in the default cluster, is linked to gateway and relay, in the
        # other, on alpha. It reaches edge through gateway.
        alpha = {
          idr.mesh.etcd.other.username = "mesh-alpha-other";
          idr.mesh.templates.guest = {
            id = "aaaaaaaaaaaa";
            peers."333333333333" =
              psk
              // {
                names = ["gateway.example.test"];
                inbound.http = {
                  proto = "tcp";
                  port = 8080;
                };
              };
          };
          specialisation.unlinked.configuration.idr.mesh.templates = lib.mkForce {};
          idr.etcd.clusters.main.rbac = otherRbac;
          system.services = {
            app.idr.mesh.peers = {
              "666666666666" = {
                etcd = "other";
                names = ["gateway.example.test"];
                routes = ["777777777777"];
              };
              "888888888888".etcd = "other";
            };
            gateway = service {
              id = "666666666666";
              body = "gateway";
              peers = {
                "222222222222" = {
                  etcd = "main";
                  names = ["app.example.test"];
                  routes = ["777777777777"];
                };
                "777777777777" = psk;
              };
            };
            relay = service {
              id = "888888888888";
              body = "relay";
              peers."222222222222".etcd = "main";
            };
            # front and backend, in the default cluster, are linked. backend
            # is an instance of beta's app, which front does not reach.
            front = {
              imports = [
                (meshFixture.mkService {
                  id = "555555555555";
                  body = "front";
                  peers = [];
                })
              ];
              idr.mesh.peers."333333333333" = {
                link = true;
                names = ["backend.example.test"];
                inbound.http.enable = false;
              };
            };
            backend = {
              imports = [
                (meshFixture.mkService {
                  id = "333333333333";
                  body = "backend";
                  peers = [];
                })
              ];
              idr.mesh.peers."555555555555".link = true;
            };
          };
          specialisation.unlinked.configuration.system.services = {
            app.idr.mesh.peers = lib.mkForce {"333333333333" = psk;};
            gateway.idr.mesh.peers = lib.mkForce {"777777777777" = psk;};
            relay.idr.mesh.peers = lib.mkForce {};
            front.idr.mesh.peers = lib.mkForce {};
            backend.idr.mesh.peers = lib.mkForce {};
          };
        };
        # edge reaches gateway over WireGuard in the other cluster.
        beta = {
          idr.mesh.etcd.other.username = "mesh-beta-other";
          system.services.app.idr.mesh.peers."aaaaaaaaaaaa" = psk;
          system.services.edge = service {
            id = "777777777777";
            body = "edge";
            peers."666666666666" = psk;
          };
        };
      };

      testScript = ''
        ${meshFixture.script}
        import ipaddress

        other_prefix = "${otherPrefix}"

        def local_address(prefix, service_id):
            return prefix + ":" + ":".join(service_id[index:index + 4] for index in range(0, 12, 4)) + "::"

        # Each service knows the prefix of its cluster.
        assert "${config.nodes.alpha.system.services.app.idr.mesh.ipv6Prefix}" == mesh_prefix
        assert "${config.nodes.alpha.system.services.gateway.idr.mesh.ipv6Prefix}" == other_prefix

        app_address = local_address(mesh_prefix, "222222222222")
        gateway_address = local_address(other_prefix, "666666666666")

        def get(host, service):
            return inside(
                f"curl --noproxy '*' --fail --silent --show-error --connect-timeout 2 --max-time 4 http://{host}:8080/",
                service,
            )

        def links(service):
            return inside("ip -json link show type veth | jq -c '[.[].ifname | select(startswith(\"idrn\"))]'", service)

        def invocations():
            return {
                unit: alpha.succeed(f"systemctl show {unit}.service --property=InvocationID --value").strip()
                for unit in ["app", "gateway", "relay", "front", "backend"] + [f"idr-mesh-netns@{service}" for service in ["app", "gateway", "relay", "front", "backend"]]
            }

        requests = {
            "gateway": [
                ("666666666666.mesh", "app", "gateway"),
                ("gateway.example.test", "app", "gateway"),
                ("222222222222.mesh", "gateway", "alpha"),
                ("app.example.test", "gateway", "alpha"),
                ("777777777777.mesh", "app", "edge"),
            ],
            "relay": [
                ("888888888888.mesh", "app", "relay"),
                ("222222222222.mesh", "relay", "alpha"),
            ],
        }

        def linked(*peers):
            for peer in peers:
                for host, service, body in requests[peer]:
                    reply = alpha.wait_until_succeeds(get(host, service), timeout=30)
                    assert reply.strip() == body, (host, reply)

        backend_address = local_address(mesh_prefix, "333333333333")
        front_address = local_address(mesh_prefix, "555555555555")

        def composed():
            for host in ["333333333333.mesh", "backend.example.test"]:
                reply = alpha.wait_until_succeeds(get(host, "front"), timeout=30)
                assert reply.strip() == "backend", (host, reply)
                resolved = alpha.succeed(inside(f"getent ahostsv6 {host}", "front"))
                assert {ipaddress.ip_address(line.split()[0]) for line in resolved.splitlines()} == {ipaddress.ip_address(backend_address)}, resolved

        setup_mesh()
        with subtest("CoreDNS loads the views of stopped workloads and routes before the gateway starts"):
            alpha.wait_for_unit("idr-network-dns.service")
            dns = json.loads(alpha.succeed("cat /etc/idr-mesh/dns.json"))
            gateway = dns["services"]["gateway"]
            routed = dns["routed"]["app"]["777777777777"]["zone"]
            for zone in [gateway["zone"], gateway["namesZone"], routed]:
                alpha.succeed(f"grep -q ' IN SOA ' {zone}", f"test -f {zone}.weights")
            alpha.fail("journalctl -b -u idr-network-dns -o cat | grep 'plugin/file: Failed to open'")

        alpha.succeed("systemctl start gateway.service relay.service front.service backend.service")
        beta.succeed("systemctl start edge.service")
        for service in ["gateway", "relay", "front", "backend"]:
            wait_registered(alpha, service)
        wait_registered(beta, "edge")

        with subtest("each cluster holds its own services"):
            other = alpha.succeed(admin + f"get /idr/mesh/{other_prefix}/services/ --prefix --keys-only")
            main = alpha.succeed(admin + f"get {scope} --prefix --keys-only")
            for service_id in ["666666666666", "777777777777"]:
                assert f"/{service_id}/instances/" in other, other
                assert service_id not in main, main
            assert "222222222222" not in other, other
            for machine, peer, service, body in [(beta, "666666666666", "edge", "gateway"), (alpha, "777777777777", "gateway", "edge")]:
                reply = machine.wait_until_succeeds(request(peer, service), timeout=60)
                assert reply.strip() == body, reply

        with subtest("linked services reach each other at their local addresses"):
            linked("gateway", "relay")
            published = alpha.succeed(f"cat {routed}")
            assert "777777777777.mesh. IN AAAA " in published
            alpha.succeed("systemctl reload idr-network-dns")
            assert alpha.succeed(f"cat {routed}") == published
            route = alpha.succeed(inside(f"ip -6 route get {gateway_address}", "app")).split()
            assert ipaddress.ip_address(route[route.index("src") + 1]) == ipaddress.ip_address(app_address), route
            # The link carries nothing from other addresses.
            interfaces = json.loads(alpha.succeed(inside("ip -json -6 address show dev idr-mesh", "app")))
            mesh_address = interfaces[0]["addr_info"][0]["local"]
            alpha.fail(inside(f"curl --noproxy '*' --fail --silent --connect-timeout 2 --interface {mesh_address} http://[{gateway_address}]:8080/", "app"))

        with subtest("a link in one cluster reaches only the peer's local instance"):
            composed()
            beta_address = json.loads(beta.succeed(inside("ip -json -6 address show dev idr-mesh")))[0]["addr_info"][0]["local"]
            alpha.wait_until_succeeds(inside(f"curl --noproxy '*' --fail --silent --connect-timeout 2 http://[{beta_address}]:8080/"), timeout=30)
            alpha.fail(inside(f"curl --noproxy '*' --fail --silent --connect-timeout 2 http://[{beta_address}]:8080/", "front"))
            # front's inbound admits nothing from backend: refused at once
            # rather than dropped.
            alpha.succeed(inside(f"curl --noproxy '*' --silent --connect-timeout 2 http://[{front_address}]:8080/", "backend") + " && false || test $? -eq 7")

        with subtest("a declared link and transit survive application stops"):
            app = alpha.succeed("systemctl show app.service --property=InvocationID --value")
            alpha.succeed("systemctl stop relay.service")
            alpha.succeed(links("app") + " | jq -e 'length == 2'")
            alpha.fail(get("888888888888.mesh", "app"))
            # app keeps its local address on the remaining link.
            linked("gateway")
            alpha.succeed("systemctl start relay.service")
            linked("gateway", "relay")
            alpha.succeed("systemctl stop gateway.service")
            # Transit belongs to the namespace, independent of the local HTTP server.
            assert alpha.succeed(get("777777777777.mesh", "app")).strip() == "edge"
            alpha.succeed("systemctl start gateway.service")
            linked("gateway", "relay")
            assert alpha.succeed("systemctl show app.service --property=InvocationID --value") == app

        with subtest("attach an existing namespace and preserve the ordinary network"):
            assert ${toString config.nodes.alpha.idr.mesh.attachmentCapacity} == 32767 - 30000 - 5
            key = "a" * 64
            other = "b" * 64
            name = f"idr-attached-{key}-guest"
            view = f"/run/idr-mesh-attachments/views/{key}.json"
            ctl = "idr-mesh ctl "
            join = ctl + f"attach guest {key} /run/netns/caller example"
            leave = ctl + f"detach {key}"
            public = "ip netns exec caller "
            service = "aaaaaaaaaaaa.mesh"
            alpha.succeed("ip netns add caller", "ip -n caller link set lo up", "ip -n caller addr add 192.0.2.1/32 dev lo")
            # Drop large outer packets silently before the first probe.
            # WireGuard on IPv4 leaves at most 1340 bytes inside the tunnel.
            beta.succeed(
                "nft add table ip mesh_test_mtu",
                "nft 'add chain ip mesh_test_mtu out { type filter hook output priority -60; policy accept; }'",
                "nft 'add rule ip mesh_test_mtu out udp dport 30000-32767 ip length > 1400 counter drop'",
            )
            alpha.succeed("systemd-run --unit=example --property=NetworkNamespacePath=/run/netns/caller ${lib.getExe pkgs.pkgsLinux.busybox} httpd -f -p '[::]:8080' -h ${pkgs.writeTextDir "index.html" "example"}")
            alpha.fail(ctl + f"attach unknown {key} /run/netns/caller", ctl + f"attach guest {key} /proc/1/ns/net")
            alpha.succeed(join)
            wait_registered(alpha, name)
            alpha.wait_until_succeeds(f"jq -e '.state.address and (.state.aliases[\"gateway.example.test\"] == \"333333333333\") and any(.state.peers[]; .weight != null)' {view}")
            alpha.fail(ctl + f"attach guest {other} /run/netns/caller example", join.replace("example", "replacement"))
            initial = alpha.succeed(public + "wg show idr-mesh public-key")
            # netd's socket restarts without detaching, also while netd is idle.
            alpha.succeed("systemctl restart idr-mesh-netd", "systemctl stop idr-mesh-netd.service", "timeout 30 systemctl restart idr-mesh-netd.socket")
            alpha.succeed(join, ctl + f"readiness {key} ready")
            assert alpha.succeed(public + "wg show idr-mesh public-key") == initial
            # A record that cannot be read never counts as detached.
            entry = f"/run/idr-mesh-attachments/{key}.json"
            alpha.succeed(f"cp -p {entry} /run/entry", f"echo '{{\"version\":9,\"state\":{{}}}}' > {entry}")
            alpha.fail(leave)
            alpha.succeed(public + "wg show idr-mesh", f"mv /run/entry {entry}")
            def guest():
                return beta.wait_until_succeeds(request("aaaaaaaaaaaa"), timeout=40).strip()
            assert guest() == "example"
            address = alpha.succeed(f"jq -er .state.address {view}").strip()
            # Keep traffic flowing while the network daemon samples the new peer.
            beta.wait_until_succeeds(
                request("aaaaaaaaaaaa") + " > /dev/null && "
                + f"ip -n idr-mesh-app -6 -j route get {address} | jq -e '.[0].metrics[0].mtu | . >= 1280 and . <= 1340'",
                timeout=90,
            )
            assert "counter packets 0 " not in beta.succeed("nft list chain ip mesh_test_mtu out")
            alpha.succeed("ip -n caller link show dev idr-mesh | grep 'mtu 1420 '")
            large = request("aaaaaaaaaaaa") + (" -H 'X-Pad: " + "p" * 600 + "'") * 4
            assert beta.succeed(large).strip() == "example"
            beta.succeed("nft delete table ip mesh_test_mtu")
            metrics = "idr-mesh metrics /run/attached.prom && cat /run/attached.prom"
            sample = alpha.succeed(metrics)
            labels = 'template="guest",pool="guest",service="aaaaaaaaaaaa"'
            assert f"idr_mesh_attachments_ready{{{labels}}} 1" in sample and key not in sample, sample
            assert alpha.succeed(public + f"curl --noproxy '*' --fail --silent --connect-timeout 2 http://[{beta_address}]:8080/").strip() == "beta"
            alpha.succeed(ctl + f"readiness {key} draining")
            beta.wait_until_fails(inside("getent ahostsv6 " + service),timeout=30)
            sample = alpha.succeed(metrics)
            assert f"idr_mesh_attachments_draining{{{labels}}} 1" in sample and 'reason="readiness"' not in sample
            alpha.succeed(ctl + f"readiness {key} unready")
            sample = alpha.succeed(metrics)
            assert f'idr_mesh_attachment_issues{{reason="readiness",{labels}}} 1' in sample
            alpha.succeed(leave, leave)
            alpha.fail("ip -n caller link show idr-mesh")
            alpha.succeed("ip -n caller address show lo | grep 192.0.2.1", f"test ! -e {view}")
            alpha.succeed(join.replace(key, other), ctl + f"readiness {other} ready", leave)
            assert guest() == "example"
            fresh = alpha.succeed(public + "wg show idr-mesh public-key")
            assert fresh != initial
            alpha.succeed("ip -n caller link del idr-mesh")
            alpha.fail(join)
            alpha.succeed(ctl + "refresh-attachments")
            # A thread in another namespace would open the next tunnel's socket there.
            netd = alpha.succeed("systemctl show idr-mesh-netd -P MainPID").strip()
            assert len(set(alpha.succeed(f"readlink /proc/{netd}/task/*/ns/net").split())) == 1
            assert alpha.succeed(public + "wg show idr-mesh public-key") == fresh
            assert guest() == "example"

        with subtest("a running attached instance follows machine connectivity"):
            for machine in members.values():
                machine.succeed("/run/booted-system/specialisation/connected/bin/switch-to-configuration test", timeout=180)
            route = "ip -n caller -6 -j route get " + beta_address + " | jq -e '.[0].metrics[0].mtu == 1416'"
            alpha.wait_until_succeeds(public + "wg show idr-mesh endpoints | grep -F '${config.nodes.alpha.idr.connectivity.ipv6Prefix}:'", timeout=90)
            assert guest() == "example"
            # Only the port that all of the machines' services share still works.
            # It leaves less room than the interface has.
            for machine in members.values():
                machine.succeed(
                    "nft add table inet mesh_test_direct",
                    "nft 'add chain inet mesh_test_direct in { type filter hook input priority -10; policy accept; }'",
                    "nft 'add rule inet mesh_test_direct in iifname != \"idr-connect\" udp dport 30000-32767 drop'",
                )
            assert guest() == "example"
            alpha.wait_until_succeeds(route, timeout=30)
            # A new instance finds the same path, with room for its headers.
            alpha.succeed(
                "ip netns add second",
                "ip -n second link set lo up",
                "systemd-run --property=NetworkNamespacePath=/run/netns/second ${lib.getExe pkgs.pkgsLinux.busybox} httpd -f -p '[::]:8080' -h ${pkgs.writeTextDir "index.html" "second"}",
                ctl + f"attach guest {key} /run/netns/second second",
            )
            alpha.wait_until_succeeds(f"jq -e .state.address {view}", timeout=30)
            second = request(alpha.succeed(f"jq -r .state.address {view}").strip())
            beta.wait_until_succeeds(second, timeout=60)
            alpha.wait_until_succeeds(route.replace("caller", "second"), timeout=10)
            assert beta.succeed(large.replace(request("aaaaaaaaaaaa"), second)).strip() == "second"
            assert alpha.succeed(public + "wg show idr-mesh public-key") == fresh
            alpha.succeed(leave, "test $(ls /run/idr-network/wireguard | wc -l) -eq 1")
            for machine in members.values():
                machine.succeed("nft delete table inet mesh_test_direct")

        with subtest("a withdrawn template leaves no attachment behind"):
            # A deployment that removes the mesh as well stops all of these.
            alpha.succeed("systemctl stop idr-mesh-attachments-owner idr-mesh-attachments idr-mesh-netd.socket idr-mesh-netd.service idr-mesh-agent", timeout=60)
            alpha.fail("ip -n caller link show idr-mesh")
            alpha.fail("systemctl is-failed idr-mesh-attachments-owner")
            alpha.succeed("sysctl fs.inotify.max_queued_events=16", "systemctl start idr-mesh-netd.socket idr-mesh-agent")
            # The owner is stopped, as when an attachment arrives after it ended
            # and before the new configuration.
            alpha.succeed(join.replace(key, other))
            wait_registered(alpha, name.replace(key, other))

        with subtest("the agent reads a record only for a change, also one whose notification is lost"):
            agent = "$(systemctl show idr-mesh-agent --property=MainPID --value)"
            alpha.wait_until_succeeds("test $(ls /run/idr-mesh-agent/registered | wc -l) -eq 6")
            opens = alpha.succeed(f"timeout 10 ${lib.getExe pkgs.pkgsLinux.strace} -f -qq -e trace=openat -p {agent} 2>&1 || true")
            assert "openat" in opens and "idr-mesh-attachments/" not in opens, opens
            alpha.succeed(
                f"kill -STOP {agent}",
                "cd /run/idr-mesh-attachments && touch a && for n in $(seq 20); do mv a b; mv b a; done; rm a",
                ctl + f"readiness {other} ready",
                f"kill -CONT {agent}",
            )
            alpha.wait_until_succeeds(admin + f"get {scope}aaaaaaaaaaaa/health/ --prefix --print-value-only | grep '\"ready\"'", timeout=20)

        with subtest("removing and adding a link restarts no workload"):
            before = invocations()
            alpha.succeed("/run/booted-system/specialisation/unlinked/bin/switch-to-configuration test", timeout=180)
            assert invocations() == before
            alpha.wait_until_fails("ip -n caller link show idr-mesh", timeout=30)
            alpha.succeed("ip -n caller address show lo | grep 192.0.2.1", ctl + f"detach {other}")
            alpha.wait_until_succeeds("test -z \"$(ls /var/lib/idr-mesh-agent | grep idr-attached)\"", timeout=30)
            assert alpha.succeed(links("app")).strip() == "[]"
            alpha.wait_until_fails(get("666666666666.mesh", "app"), timeout=30)
            assert alpha.succeed(links("front")).strip() == "[]"
            alpha.wait_until_fails(get("333333333333.mesh", "front"), timeout=30)
            alpha.succeed("/run/booted-system/bin/switch-to-configuration test", timeout=180)
            assert invocations() == before
            linked("gateway", "relay")
            composed()
      '';
    });
  };
}
