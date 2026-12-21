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
      };

      nodes = {
        # app, in the default cluster, is linked to gateway and relay, in the
        # other, on alpha. It reaches edge through gateway.
        alpha = {
          idr.mesh.etcd.other.username = "mesh-alpha-other";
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

        with subtest("removing and adding a link restarts no workload"):
            before = invocations()
            alpha.succeed("/run/booted-system/specialisation/unlinked/bin/switch-to-configuration test", timeout=180)
            assert invocations() == before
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
