top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.network-connectivity = pkgs.testers.runNixOSTest {
      name = "network-connectivity";
      imports = with top.self.modules.nixosTest; [disk-storage kvm-clock];
      nodes = let
        tools = {pkgs, ...}: {
          boot.kernelModules = ["wireguard"];
          environment.systemPackages = [pkgs.wireguard-tools pkgs.jq pkgs.nftables];
          networking.firewall.enable = false;
        };
        # The stable addresses stand for a connectivity service that
        # translates them. Here they are on the uplink itself.
        uplink = v4: v6: {
          networking.interfaces.eth1 = {
            ipv4.addresses =
              map (address: {
                inherit address;
                prefixLength = 24;
              })
              v4;
            ipv6.addresses =
              map (address: {
                inherit address;
                prefixLength = 64;
              })
              v6;
          };
        };
      in {
        client = {
          imports = [
            top.self.modules.nixos.network
            tools
            (uplink ["10.250.0.9" "10.88.0.9"] ["fd50::9" "2001:db8:50::9"])
            {options.idr.connectivity.enable = lib.mkEnableOption "the simulated connectivity service";}
          ];
          config = {
            idr.connectivity.enable = true;
            idr.network = {
              namespaces.app = {};
              wireguardMTU.interfaces.tunnel = {
                interface = "wg0";
                namespace = "app";
                transportNamespace = "root";
                fallbackMTU = 1420;
              };
            };
            specialisation.adaptive.configuration.idr.network.wireguardMTU.enable = true;
          };
        };
        server.imports = [
          tools
          (uplink ["10.250.0.1" "10.250.0.2" "10.88.0.1"] ["fd50::1" "fd50::2" "2001:db8:50::1"])
        ];
      };

      testScript = ''
        import json
        import shlex
        import time

        start_all()
        client.wait_for_unit("multi-user.target")
        server.wait_for_unit("multi-user.target")

        def status():
            return json.loads(client.succeed("idr-network status"))["observed"]

        def acknowledged(generation):
            client.wait_until_succeeds(
                f"jq -e '. == {{version: 1, generation: \"{generation}\"}}' /run/idr-network/connectivity.json",
                timeout=20,
            )

        def path(machine, selected, **fields):
            addresses = {"ipv4": f"10.250.0.{machine}", "ipv6": f"fd50::{machine}"}
            return {
                **addresses,
                "selected": addresses[selected],
                "physical": {"ipv4": "10.88.0.1", "ipv6": "2001:db8:50::1"}[selected],
                "port": None,
                "overhead": 0,
                "maxPathMTU": 1500,
                **fields,
            }

        def replace(content):
            client.succeed(
                "mkdir -p /run/idr-connectivity",
                f"printf %s {shlex.quote(content)} > /run/idr-connectivity/next",
                "mv /run/idr-connectivity/next /run/idr-connectivity/paths.json",
            )

        def publish(generation, *paths):
            replace(json.dumps({"version": 1, "generation": generation, "paths": paths}))

        def show(machine, field):
            command = {client: "ip netns exec idr-app wg show wg0"}.get(machine, "ip netns exec alpha wg show wg0")
            return dict(line.split("\t", 1) for line in machine.succeed(f"{command} {field}").splitlines())

        def mtu(peer):
            route = json.loads(client.succeed(f"ip -n idr-app -j -6 route get fd10::{peer}"))[0]
            link = json.loads(client.succeed("ip -n idr-app -j link show dev wg0"))[0]
            return route["metrics"][0]["mtu"] if route.get("metrics") else link["mtu"]

        def wait_mtu(peer, expected):
            retry(lambda _: mtu(peer) == expected, timeout_seconds=60)

        def ping(peer, size=56):
            return f"ip netns exec idr-app ping -c 1 -W 2 -s {size} fd10::{peer}"

        servers = {"a": ("alpha", 1), "b": ("beta", 2)}
        keys = {}
        client.succeed("wg genkey > /run/key")
        public = client.succeed("wg pubkey < /run/key").strip()
        for peer, (name, number) in servers.items():
            keys[peer] = server.succeed(f"wg genkey | tee /run/{name} | wg pubkey").strip()
            server.succeed(
                f"ip netns add {name}",
                "ip link add wg0 type wireguard",
                f"wg set wg0 listen-port 5100{number} private-key /run/{name} peer {public} allowed-ips fd10::9/128",
                f"ip link set wg0 netns {name}",
                f"ip -n {name} address add fd10::{peer}/64 dev wg0 nodad",
                f"ip -n {name} link set wg0 up",
            )

        def create_tunnel(alpha):
            # WireGuard sends no notification for a new peer or endpoint.
            client.succeed(
                "ip link add wg0 type wireguard",
                "ip link set wg0 netns idr-app",
                "ip -n idr-app address add fd10::9/64 dev wg0 nodad",
                "ip -n idr-app link set wg0 up",
                "ip netns exec idr-app wg set wg0 listen-port 51009 private-key /run/key"
                f" peer {keys['a']} endpoint {alpha}:51001 allowed-ips fd10::a/128"
                f" peer {keys['b']} endpoint 10.250.0.2:51002 allowed-ips fd10::b/128 persistent-keepalive 25",
            )

        with subtest("leave WireGuard alone before any paths are published"):
            create_tunnel("10.250.0.1")
            for peer in servers:
                client.wait_until_succeeds(ping(peer), timeout=20)
            before = status()
            assert before["connectivity"] == {"published": None, "applied": None, "pending": False}, before
            assert before["wireguardMTU"]["devices"] == 0, before
            client.fail("test -e /run/idr-network/connectivity.json")

        with subtest("the command can read a report from the daemon running before a switch"):
            report = "/run/idr-network/status.json"
            client.succeed("systemctl kill --signal=STOP idr-networkd")
            try:
                client.succeed(
                    f"jq 'del(.state.wireguardMTU.switches, .state.connectivity)' {report} > /tmp/previous",
                    f"cat /tmp/previous > {report}",
                )
                assert status()["wireguardMTU"]["switches"] == 0
            finally:
                client.succeed("systemctl kill --signal=CONT idr-networkd")

        with subtest("move a quiet peer to the other family and tell the remote end"):
            server.succeed(
                "nft add table inet test",
                "nft 'add chain inet test input { type filter hook input priority 0; policy accept; }'",
                "nft add rule inet test input ip daddr 10.250.0.1 udp dport 51001 drop",
            )
            client.fail(ping("a"))
            publish("move", path(1, "ipv6"), path(2, "ipv4"))
            acknowledged("move")
            endpoints = show(client, "endpoints")
            assert endpoints == {keys["a"]: "[fd50::1]:51001", keys["b"]: "10.250.0.2:51002"}, endpoints
            assert show(client, "persistent-keepalive") == {keys["a"]: "off", keys["b"]: "25"}
            # Nothing but the move itself sends traffic to this peer.
            retry(lambda _: show(server, "endpoints")[public] == "[fd50::9]:51009", timeout_seconds=15)
            server.succeed("ip netns exec alpha ping -c 1 -W 2 fd10::9")
            assert {peer: mtu(peer) for peer in servers} == {"a": 1420, "b": 1420}

        with subtest("acknowledge a new generation of the same paths without touching a peer"):
            before = status()["wireguardMTU"]
            assert (before["switches"], before["changes"]) == (1, 0), before
            publish("same", path(1, "ipv6"), path(2, "ipv4"))
            acknowledged("same")
            after = status()["wireguardMTU"]
            assert all(after[key] == before[key] for key in ["switches", "changes", "lookups", "rounds"]), after

        with subtest("lower the route before a move to a shared path"):
            server.succeed("nft flush chain inet test input")
            client.succeed(
                "nft add table inet test",
                "nft 'add chain inet test output { type filter hook output priority 0; policy accept; }'",
                "nft add counter inet test oversize",
                # The shared path takes 8 of the bytes behind the IPv6 headers.
                "nft 'add rule inet test output ip daddr 10.250.0.1 udp dport 51001 ip length > 1472 counter name oversize'",
                "systemd-run --unit=traffic -p NetworkNamespacePath=/run/netns/idr-app ${pkgs.iputils}/bin/ping -q -i 0.005 -s 4000 fd10::a",
            )

            def oversize():
                return json.loads(client.succeed("nft -j list counter inet test oversize"))["nftables"][-1]["counter"]["packets"]

            relayed = path(1, "ipv4", physical="2001:db8:50::1", port=3478, overhead=8)
            publish("relay", relayed, path(2, "ipv4"))
            acknowledged("relay")
            assert {peer: mtu(peer) for peer in servers} == {"a": 1412, "b": 1420}
            assert show(client, "endpoints")[keys["a"]] == "10.250.0.1:51001"
            client.succeed(ping("a", 4000), "sleep 1")
            assert oversize() == 0, oversize()

        with subtest("keep the paths in use while the file is invalid or missing"):
            replace('{"version": 1, "generation": "broken", "paths": [{}]}')
            retry(lambda _: "connectivity" in status()["wireguardMTUErrors"], timeout_seconds=20)
            acknowledged("relay")
            client.succeed("rm -r /run/idr-connectivity")
            client.wait_until_succeeds("test ! -e /run/idr-network/connectivity.json", timeout=20)
            client.succeed("systemctl restart idr-networkd.service")
            assert mtu("a") == 1412
            assert show(client, "endpoints")[keys["a"]] == "10.250.0.1:51001"

        with subtest("follow a published path again on a recreated interface"):
            client.succeed("ip -n idr-app link del wg0")
            publish("again", relayed, path(2, "ipv4"))
            acknowledged("again")
            create_tunnel("[fd50::1]")
            wait_mtu("a", 1412)
            retry(lambda _: show(client, "endpoints")[keys["a"]] == "10.250.0.1:51001", timeout_seconds=40)
            client.succeed(ping("a", 4000))

        with subtest("restore the full size on a direct path and move a peer with keepalives"):
            publish("direct", path(1, "ipv4"), path(2, "ipv6"))
            acknowledged("direct")
            assert {peer: mtu(peer) for peer in servers} == {"a": 1420, "b": 1420}
            assert show(client, "endpoints")[keys["b"]] == "[fd50::2]:51002"
            assert show(client, "persistent-keepalive") == {keys["a"]: "off", keys["b"]: "25"}
            client.succeed(ping("b"))
            retry(lambda _: oversize() > 0, timeout_seconds=10)

        with subtest("open a direct path behind an unchanged address without traffic, a bounded number of times"):
            client.succeed("systemctl stop traffic.service")
            publish("shared", relayed, path(2, "ipv6"))
            acknowledged("shared")
            # WireGuard answers the last data within ten seconds.
            time.sleep(12)
            server.succeed(
                "nft add counter inet test opening",
                "nft insert rule inet test input ip daddr 10.250.0.1 udp dport 51001 counter name opening",
            )

            def opening():
                return json.loads(server.succeed("nft -j list counter inet test opening"))["nftables"][-1]["counter"]["packets"]

            before = status()["wireguardMTU"]["switches"]
            publish("opened", path(1, "ipv4"), path(2, "ipv6"))
            acknowledged("opened")
            retry(lambda _: opening() >= 1, timeout_seconds=2)
            retry(lambda _: opening() >= 4, timeout_seconds=15)
            publish("opened again", path(1, "ipv4"), path(2, "ipv6"))
            acknowledged("opened again")
            time.sleep(5)
            assert opening() == 4, opening()
            assert status()["wireguardMTU"]["switches"] == before
            assert show(client, "persistent-keepalive") == {keys["a"]: "off", keys["b"]: "25"}

        with subtest("follow the uplink behind a stable address with per-peer adjustment"):
            shared = path(1, "ipv6", port=40000, overhead=4)
            client.succeed(
                "ip -6 route add 2001:db8:50::1/128 dev eth1 mtu 1400",
                "/run/booted-system/specialisation/adaptive/bin/switch-to-configuration test",
            )
            publish("adaptive", shared, path(2, "ipv4"))
            acknowledged("adaptive")
            wait_mtu("a", 1316)
            client.succeed(ping("a", 4000), "ip -6 route del 2001:db8:50::1/128 dev eth1 mtu 1400")
            wait_mtu("a", 1416)
            client.wait_until_succeeds(ping("b") + " && ip -n idr-app link show dev wg0 | grep 'mtu 1440 '", timeout=60)

        with subtest("return to the usual size without per-peer adjustment and withdraw the paths"):
            client.succeed("/run/booted-system/bin/switch-to-configuration test")
            wait_mtu("b", 1420)
            wait_mtu("a", 1416)
            publish("none")
            acknowledged("none")
            assert mtu("a") == 1420
            assert show(client, "endpoints")[keys["a"]] == "[fd50::1]:51001"
            assert "proto 178" not in client.succeed("ip -n idr-app -6 route show dev wg0")

        with subtest("a down interface gives up retiring aliases without any published paths"):
            assert show(client, "endpoints")[keys["b"]] == "10.250.0.2:51002"
            client.succeed(
                "ip -n idr-app link set wg0 down",
                f"ip netns exec idr-app wg set wg0 peer {keys['a']} endpoint [fd50:1::1:abcd]:51001",
            )
            assert show(client, "endpoints")[keys["a"]] == "[fd50:1::1:abcd]:51001"
            before = status()["wireguardMTU"]
            replace(json.dumps({
                "version": 1, "generation": "retire", "paths": [],
                "renumber": [["10.250.0.2", "fd50::2"], ["fd50:1::/32", "fd50::/48"]],
            }))
            acknowledged("retire")
            assert show(client, "endpoints") == {keys["a"]: "[fd50::1]:51001", keys["b"]: "[fd50::2]:51002"}
            after = status()["wireguardMTU"]
            assert after["switches"] == before["switches"] + 2
            assert all(after[key] == before[key] for key in ["changes", "lookups", "rounds"])
            publish("retired")
            acknowledged("retired")
            client.succeed(
                "ip -n idr-app address replace fd10::9/64 dev wg0 nodad",
                "ip -n idr-app link set wg0 up",
            )
            for peer in servers:
                client.wait_until_succeeds(ping(peer), timeout=20)
      '';
    };
  };
}
