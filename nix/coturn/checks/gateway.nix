# coturn gateways on beta, one relaying to the internet and one into the mesh,
# for clients on alpha's host, which stands in for the internet, and for a
# mesh service there, which allocates over the mesh and receives relayed
# media.
top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    inherit (pkgs) pkgsLinux;
    attachment = import ../../testing/mesh-attachment.nix {inherit top lib pkgs;};
    coturn = top.self.packages.${pkgsLinux.stdenv.hostPlatform.system}.coturn;
    turnId = "777777777777";
    meshTurnId = "888888888888";
    privateTurnId = "999999999999";
    stunId = "666666666666";
    mediaId = "555555555555";
    certificate = name:
      pkgsLinux.runCommand "coturn-test-${name}.pem" {nativeBuildInputs = [pkgsLinux.openssl];} ''
        openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout key.pem -out cert.pem -subj /CN=${name} -days 3650
        cat cert.pem key.pem > $out
      '';
    dhParameters = name: pkgsLinux.runCommand "coturn-test-dh-${name}.pem" {nativeBuildInputs = [pkgsLinux.openssl];} "openssl dhparam -dsaparam -out $out 2048";
  in {
    checks.coturn-gateway = pkgs.testers.runNixOSTest ({meshFixture, ...}: let
      psk.exec = "printf %s ${meshFixture.psk}";
      # An ordinary service and Pods.
      media = {
        imports = [top.self.modules.service.mesh];
        idr.mesh = {
          id = mediaId;
          peers.${turnId} = {inherit psk;};
          peers.${privateTurnId} = {inherit psk;};
          peers.${stunId} = {inherit psk;};
          peers.${meshTurnId} = {
            inherit psk;
            inbound.relay = {
              proto = "udp";
              port = {
                from = 3480;
                to = 3481;
              };
            };
          };
        };
      };
    in {
      imports = [(lib.modules.importApply ../../mesh/checks/fixture.nix {inherit top;})];
      name = "coturn-gateway";

      defaults = {
        environment.systemPackages = [coturn pkgsLinux.openssl pkgsLinux.iproute2 pkgsLinux.conntrack-tools];
        systemd.tmpfiles.rules = [
          "C /run/mesh-test-secrets/turn-rest 0400 root root - ${pkgsLinux.writeText "turn-rest" "north"}"
          "C /run/mesh-test-secrets/turn-db 0400 root root - ${pkgsLinux.writeText "turn-db" "south"}"
          "C /run/mesh-test-secrets/turn-db-previous 0400 root root - ${pkgsLinux.writeText "turn-db" "south"}"
          "C /run/mesh-test-secrets/turn-tls 0400 root root - ${certificate "one"}"
          # A file of the machine, which its secret's group reads.
          "C /run/turn-dh/parameters.pem 0440 root root - ${dhParameters "one"}"
        ];
      };

      nodes = {
        # The internet's clients and peers, on the host, and a mesh service
        # that uses the internet gateway as a client and receives media that the
        # mesh gateway relays.
        alpha = {
          networking.firewall.trustedInterfaces = ["eth1"];
          idr.mesh.templates = (attachment.declare meshFixture.prefix {media.declaration = media;}).policies;
          system.services.media = {
            imports = [media];
            process.argv = [(lib.getExe' coturn "turnutils_peer") "-p" "3480"];
            systemd.service = {
              wantedBy = lib.mkOverride 900 [];
              serviceConfig.DynamicUser = true;
            };
          };
        };
        beta = {
          idr.network.physical.enable = true;
          networking.firewall.filterForward = true;
          # Internet access from the mesh needs a name server, which nothing
          # asks here.
          idr.network.dns.nameservers = ["192.168.1.1"];
          system.services.turn = {config, ...}: {
            imports = [top.self.modules.service.coturn];
            idr.secrets.turn-dh.path = "/run/turn-dh/parameters.pem";
            idr.mesh = {
              id = turnId;
              peers.${mediaId}.psk = meshFixture.secret "psk";
            };
            idr.coturn.relay = "internet";
            idr.coturn.public.sources = top.idr-lib.allNetworks;
            idr.coturn.settings = {
              realm = "turn.test";
              use-auth-secret = true;
              static-auth-secret = meshFixture.secret "turn-rest";
              cert = meshFixture.secret "turn-tls";
              pkey = meshFixture.secret "turn-tls";
              dh-file = config.idr.secrets.turn-dh;
              dtls = true;
              min-port = 20000;
              max-port = 20255;
              # Allocations that clients leave end soon, so that generations
              # drain within the test.
              max-allocate-lifetime = 60;
              # The test's internet is a private network.
              denied-peer-ip = ["10.0.0.0-10.255.255.255"];
            };
            systemd.service.wantedBy = lib.mkOverride 900 [];
          };
          system.services.turnmesh = {
            imports = [top.self.modules.service.coturn];
            idr.mesh = {
              id = meshTurnId;
              peers.${mediaId}.psk = meshFixture.secret "psk";
            };
            idr.coturn = {
              relay = "mesh";
              relayTo = [mediaId];
              public.sources = top.idr-lib.allNetworks;
              settings = {
                realm = "turn.test";
                use-auth-secret = true;
                # A TCP listener on a port of the UDP relays.
                listening-port = 443;
                min-port = 443;
                max-port = 450;
                no-udp = true;
                no-tcp-relay = true;
              };
              # Equal but while clients change from one to the other.
              database.secrets."turn.test" = map meshFixture.secret ["turn-db" "turn-db-previous"];
            };
            systemd.service.wantedBy = lib.mkOverride 900 [];
          };
          system.services.turnprivate = {
            imports = [top.self.modules.service.coturn];
            idr.mesh = {
              id = privateTurnId;
              peers.${mediaId}.psk = meshFixture.secret "psk";
            };
            idr.coturn = {
              relay = "private";
              privateAddresses = ["172.29.0.1" "fdad:29::1"];
              # The realm's own peers, among those of the network.
              privatePeers = ["172.29.0.0/24" "fdad:29::/64"];
              database.allowedPeerIps."turn.test" = ["172.29.0.2" "fdad:29::2"];
              settings = {
                realm = "turn.test";
                allowed-peer-ip = [];
                static-auth-secret = meshFixture.secret "turn-rest";
                listening-port = 3491;
                no-tcp-relay = true;
              };
            };
            systemd.service.wantedBy = lib.mkOverride 900 [];
          };
          system.services.stun = {
            imports = [top.self.modules.service.coturn];
            idr.mesh.id = stunId;
            idr.mesh.peers.${mediaId}.psk = meshFixture.secret "psk";
            idr.coturn.settings.stun-only = true;
            systemd.service.wantedBy = lib.mkOverride 900 [];
          };
        };
      };

      testScript = ''
        ${meshFixture.script}
        ${attachment.script}
        import base64
        import hmac
        import json

        def status(unit):
            return json.loads(beta.succeed(f"cat /run/idr-coturn-{unit}/status.json"))["content"]

        def generations(unit, state=None):
            return [g for g in status(unit)["generations"] if state is None or g["state"] == state]

        def current(unit):
            found = generations(unit, "current")
            assert len(found) == 1, found
            return found[0]

        def client(arguments, server="192.168.1.2", machine=alpha):
            return machine.succeed(f"turnutils_uclient -c --no-even-port {arguments} {server} 2>&1")

        def lossless(output):
            assert "Total lost packets 0 (0.000000%)" in output, output

        def mesh_address(machine, service):
            return machine.succeed(inside("${pkgsLinux.iproute2}/bin/ip -6 -o address show dev idr-mesh scope global | awk '{print $4}' | cut -d/ -f1 | head -1", service)).strip()

        setup_mesh()
        alpha.succeed("systemctl start media.service")
        beta.succeed("systemctl start turn.service turnmesh.service stun.service")
        for machine, service in [(alpha, "media"), (beta, "turn"), (beta, "turnmesh"), (beta, "stun")]:
            wait_registered(machine, service)
        for unit in ["turn", "turnmesh"]:
            beta.wait_until_succeeds(f"test -s /run/idr-coturn-{unit}/status.json", timeout=60)
        alpha.succeed("systemd-run --unit=peer turnutils_peer -L 192.168.1.1 -p 3480")

        with subtest("a STUN-only gateway answers on the mesh without a relay mode"):
            server = mesh_address(beta, "stun")
            media = mesh_address(alpha, "media")
            alpha.wait_until_succeeds(inside(f"${lib.getExe' coturn "turnutils_stunclient"} {server} 2>&1 | grep -F {media}", "media"), timeout=60)

        with subtest("private TURN allocates on the attached interface for both address families"):
            # A private client and media peer on an isolated link. The IPsec
            # integration check exercises the encrypted transport.
            beta.succeed("systemctl start --no-block turnprivate.service")
            ns = "/run/idr-mesh-netns/turnprivate/namespace"
            beta.wait_until_succeeds(f"test -e {ns}")
            beta.succeed(
                "ip netns add customer",
                f"ip link add turn-attachment netns {ns} type veth peer name lan netns customer",
                f"nsenter --net={ns} ip link set turn-attachment up",
                f"nsenter --net={ns} ip address add 172.29.0.1/24 dev turn-attachment",
                f"nsenter --net={ns} ip address add fdad:29::1/64 dev turn-attachment nodad",
                "ip -n customer link set lo up",
                "ip -n customer link set lan up",
                "ip -n customer address add 172.29.0.2/24 dev lan",
                "ip -n customer address add fdad:29::2/64 dev lan nodad",
            )
            beta.wait_until_succeeds("jq -e '.content.generations[] | select(.state == \"current\")' /run/idr-coturn-turnprivate/status.json")
            sites = [("-X", "172.29.0.1", "172.29.0.2"), ("-x", "fdad:29::1", "fdad:29::2")]
            for index, (_, _, peer) in enumerate(sites):
                beta.succeed(f"systemd-run --unit=customer-media{index} ip netns exec customer ${lib.getExe' coturn "turnutils_peer"} -L {peer} -p 3480")
            # Before any private client contacts the gateway, a mesh client
            # sends to each media peer from a relay on the attachment. The
            # IPv6 relay must learn the peer from its Neighbor Advertisement.
            neigh = f"nsenter --net={ns} ip -6 neigh"
            target = "to fdad:29::2 dev turn-attachment"
            beta.succeed(f"{neigh} flush {target}", f'test -z "$({neigh} show {target})"')
            wait_registered(beta, "turnprivate")
            gateway = mesh_address(beta, "turnprivate")
            # The mesh client has the gateway as a peer before it sends.
            alpha.wait_until_succeeds(inside(f"${pkgsLinux.wireguard-tools}/bin/wg show idr-mesh allowed-ips | grep -F {gateway}/128", "media"), timeout=60)
            for flags, _, peer in sites:
                lossless(alpha.succeed(inside(f"${lib.getExe' coturn "turnutils_uclient"} -c --no-even-port -W north -u mesh -p 3491 {flags} -e {peer} -r 3480 -n 20 -z 20 {gateway} 2>&1", "media")))
            beta.succeed(f"{neigh} show {target} | grep -w lladdr")
            beta.fail("ip netns exec customer ${lib.getExe' pkgsLinux.iputils "ping"} -6 -c 1 -W 1 fdad:29::1")
            private_client = "ip netns exec customer turnutils_uclient -c --no-even-port -v -W north -u private -p 3491 -n 20 -z 20"
            for flags, server, peer in sites:
                output = beta.succeed(f"{private_client} {flags} -e {peer} -r 3480 {server} 2>&1")
                lossless(output)
                assert f"Received relay addr: {server}:" in output, output
            refused = beta.succeed(f"{private_client} -X -e 172.29.0.3 -r 3480 172.29.0.1 2>&1 || true")
            assert "error 403" in refused, refused
            beta.fail("ip netns exec customer timeout 2 bash -c 'exec 3<>/dev/tcp/172.29.0.1/61000'")
            alpha.fail("timeout 2 bash -c 'exec 3<>/dev/tcp/192.168.1.2/3491'")

        with subtest("an internet client relays to an internet peer over plain TURN, DTLS, and TLS"):
            lossless(client("-W north -u first -e 192.168.1.1 -r 3480 -n 50 -z 20"))
            for transport in ["-S", "-t -S"]:
                lossless(client(f"{transport} -W north -u secure -e 192.168.1.1 -r 3480 -n 20 -z 20 -p 5349"))
            # Two clients that both relay reach each other through the gateway.
            lossless(client("-y -m 2 -W north -u pair -n 20 -z 20"))
            assert "CN=one" in alpha.succeed("echo | openssl s_client -connect 192.168.1.2:5349 2>/dev/null | openssl x509 -noout -subject")

        with subtest("allocations go on through a new generation, which takes new ones, and the old one stops once they have ended"):
            first = current("turn")
            alpha.succeed("systemd-run --unit=long turnutils_uclient -c --no-even-port -W north -u long -e 192.168.1.1 -r 3480 -n 1000 -z 20 192.168.1.2")
            alpha.succeed("systemd-run --unit=tcp-long turnutils_uclient -T -W north -u tcplong -n 1000 -z 20 192.168.1.2")
            beta.wait_until_succeeds("test $(jq '[.content.generations[] | select(.state == \"current\") | .allocations] | add' /run/idr-coturn-turn/status.json) -ge 3", timeout=30)
            # A new shared secret, as a deployment brings it, needs a new
            # generation: the running one keeps the old one for its
            # allocations.
            beta.succeed("cp ${pkgsLinux.writeText "turn-rest" "north2"} /run/mesh-test-secrets/turn-rest")
            beta.succeed("systemctl reload turn.service", timeout=150)
            second = current("turn")
            assert second["slot"] != first["slot"], (first, second)
            assert [g["slot"] for g in generations("turn", "draining")] == [first["slot"]], status("turn")
            # Clients whose flows conntrack forgets, as after a long silence,
            # return to the generation that answered them.
            beta.succeed("nsenter --net=/run/idr-mesh-netns/turn/namespace conntrack -D -p udp; true")
            lossless(client("-W north2 -u after -e 192.168.1.1 -r 3480 -n 20 -z 20"))
            alpha.fail("turnutils_uclient -c --no-even-port -W north -u stale -e 192.168.1.1 -r 3480 -n 5 -z 20 192.168.1.2 2>&1 | grep -q 'Total lost packets 0 '")
            for unit in ["long", "tcp-long"]:
                alpha.wait_until_fails(f"systemctl is-active {unit}", timeout=60)
                lossless(alpha.succeed(f"journalctl -u {unit} -o cat"))
            beta.wait_until_succeeds("test $(jq '.content.generations | length' /run/idr-coturn-turn/status.json) -eq 1", timeout=120)
            beta.fail(f"kill -0 {first['pid']}")
            assert current("turn")["pid"] == second["pid"]

        with subtest("renewed certificates reach the running generation without a new one"):
            before = current("turn")
            beta.succeed("cp ${certificate "two"} /run/mesh-test-secrets/turn-tls")
            beta.succeed("systemctl reload turn.service", timeout=150)
            assert "CN=two" in alpha.succeed("echo | openssl s_client -connect 192.168.1.2:5349 2>/dev/null | openssl x509 -noout -subject")
            assert current("turn")["pid"] == before["pid"], status("turn")
            assert len(generations("turn")) == 1, status("turn")

        with subtest("a machine file is staged again on renewal"):
            reread = "journalctl --unit turn.service --output cat | grep --count --fixed-strings 'files that coturn reads changed' || true"
            seen = int(beta.succeed(reread))
            beta.succeed("grep --recursive --quiet --fixed-strings dh-file=/run/idr-coturn-turn/secrets/ /run/idr-coturn-turn")
            beta.succeed("cp ${dhParameters "two"} /run/turn-dh/parameters.pem")
            beta.wait_until_succeeds(f"test $({reread}) -gt {seen}", timeout=30)
            # The supervisor logs the change before it answers the reload.
            beta.wait_until_succeeds("systemctl show turn-renewal.service -p ActiveState --value | grep -Fx inactive", timeout=30)
            assert current("turn")["pid"] == before["pid"], status("turn")

        with subtest("a restarted supervisor finds its generation again, which goes on serving"):
            before = current("turn")
            main = beta.succeed("systemctl show turn.service --property=MainPID --value").strip()
            # The last request, which has its answer, came from another version.
            beta.succeed("sed -i 's#\"supervisor\":\"[^\"]*\"#\"supervisor\":\"/another-version\"#' /run/idr-coturn-turn/requested")
            beta.succeed("grep -q another-version /run/idr-coturn-turn/requested")
            beta.succeed("systemctl kill --kill-whom=main --signal=SIGKILL turn.service")
            stopped = int(beta.succeed("date +%s"))
            beta.wait_until_succeeds(f"test $(jq '.content.time' /run/idr-coturn-turn/status.json) -gt {stopped}", timeout=30)
            beta.succeed("systemctl is-active turn.service")
            assert beta.succeed("systemctl show turn.service --property=MainPID --value").strip() not in ["0", main]
            assert current("turn")["pid"] == before["pid"], status("turn")
            lossless(client("-W north2 -u restarted -e 192.168.1.1 -r 3480 -n 20 -z 20"))

        with subtest("a mesh service allocates over the mesh and gets media from the internet through the public relay"):
            gateway = status("turn")["addresses"]["mesh"]
            lossless(alpha.succeed(inside(f"${lib.getExe' coturn "turnutils_uclient"} -c --no-even-port -W north2 -u media -e 192.168.1.1 -r 3480 -n 20 -z 20 {gateway} 2>&1", "media")))

        with subtest("the mesh gateway relays a client on the internet into the mesh service of relayTo, over IPv6, and nowhere else"):
            media = mesh_address(alpha, "media")
            app = mesh_address(alpha, "app")
            lossless(client(f"-W south -u inward -e {media} -r 3480 -n 20 -z 20 -t -p 443"))
            refused = alpha.succeed(f"turnutils_uclient -c --no-even-port -W south -u elsewhere -e {app} -r 8080 -n 5 -z 20 -t -p 443 192.168.1.2 2>&1 || true")
            assert "error 403" in refused, refused

        with subtest("an attached replica gets relayed media and allocates with a credential issued to it, until it is detached"):
            replica = Attachment(alpha, "media", "replica")
            for gateway in ["turn", "turnmesh"]:
                replica.wait_connected(beta, gateway)
            replica.start("${lib.getExe' coturn "turnutils_peer"} -p 3480")
            inward = f"-W south -u replica -e {replica.address} -r 3480 -n 20 -z 20 -t -p 443"
            lossless(client(inward))
            # As the holder of the REST secret issues it: the replica gets no more.
            user = f"{int(alpha.succeed('date +%s')) + 600}:replica"
            password = base64.b64encode(hmac.digest(b"north2", user.encode(), "sha1")).decode()
            lossless(alpha.succeed(replica.inside(f"turnutils_uclient -c --no-even-port -u {user} -w {password} -e 192.168.1.1 -r 3480 -n 20 -z 20 {replica.peer('${turnId}')} 2>&1")))
            replica.detach()
            for gateway in ["turn", "turnmesh"]:
                replica.wait_gone(beta, gateway)
            alpha.succeed("systemctl is-active replica.service")
            alpha.fail(f"timeout 6 turnutils_uclient -c --no-even-port {inward} 192.168.1.2 2>&1 | grep -q 'Total lost packets 0 '")

        with subtest("the user database changes in place"):
            before = current("turnmesh")
            for name in ["turn-db", "turn-db-previous"]:
                beta.succeed(f"cp ${pkgsLinux.writeText "turn-db" "south2"} /run/mesh-test-secrets/{name}")
            beta.succeed("systemctl reload turnmesh.service", timeout=150)
            media = mesh_address(alpha, "media")
            lossless(client(f"-W south2 -u renewed -e {media} -r 3480 -n 20 -z 20 -t -p 443"))
            alpha.fail(f"turnutils_uclient -c --no-even-port -W south -u old -e {media} -r 3480 -n 5 -z 20 -t -p 443 192.168.1.2 2>&1 | grep -q 'Total lost packets 0 '")
            assert current("turnmesh")["pid"] == before["pid"], status("turnmesh")

        with subtest("a change that cannot apply fails the reload, shows in the status, and leaves the generation alone"):
            before = current("turn")
            for secret, problem in [
                ("${pkgsLinux.writeText "turn-rest" "broken\nsecret"}", "line break"),
                ("${pkgsLinux.writeText "turn-rest" "\n"}", "static-auth-secret is empty"),
            ]:
                beta.succeed(f"cp {secret} /run/mesh-test-secrets/turn-rest")
                beta.fail("systemctl reload turn.service", timeout=150)
                assert problem in status("turn")["problem"], status("turn")
                assert current("turn")["pid"] == before["pid"], status("turn")
            beta.wait_until_succeeds("grep -q '^idr_coturn_problem{gateway=\"turn\"} 1' /run/idr-coturn-turn/metrics.prom", timeout=15)
            beta.succeed("cp ${pkgsLinux.writeText "turn-rest" "north2"} /run/mesh-test-secrets/turn-rest")
            beta.succeed("systemctl reload turn.service", timeout=150)
            assert status("turn")["problem"] is None, status("turn")
            assert current("turn")["pid"] == before["pid"], status("turn")
            lossless(client("-W north2 -u fixed -e 192.168.1.1 -r 3480 -n 20 -z 20"))

        with subtest("the metrics show the generations and coturn's own metrics by slot"):
            metrics = beta.succeed("cat /run/idr-coturn-turn/metrics.prom")
            assert 'idr_coturn_generations{gateway="turn",state="current"} 1' in metrics, metrics
            assert 'turn_total_allocations{gateway="turn",slot="' in metrics, metrics
            assert 'idr_coturn_forced_stops_total{gateway="turn"} 0' in metrics, metrics
      '';
    });
  };
}
