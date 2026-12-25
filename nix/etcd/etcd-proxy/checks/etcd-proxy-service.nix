# The mesh bootstraps through a private proxy to an etcd member on another
# host, and on the member's own host over a local link. An application
# then reaches a cluster inside the mesh and the host's member, each
# through a proxy of its own.
top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.etcd-proxy-service = pkgs.testers.runNixOSTest ({
      nodes,
      hostPkgs,
      ...
    }: let
      storeId = "aaaaaaaaaaaa";
      clientId = "bbbbbbbbbbbb";
      probeId = "cccccccccccc";
      movedPrefix = "fd72:069c:42ae";
      identity = import ../../admission/identity.nix top;
      proxy = top.self.modules.service.etcd-proxy;
      # These credentials protect only public test data.
      public = value: {
        exec = "printf %s ${value}";
        secrets = {};
      };
      psk = public "Ju9LWIXXFv+NqeYQSeqy88vS/0sz0zQi3+jXbJQuugc=";
      endpoint = nodes.origin.system.services.origin.idr.etcd.clients.tablets.endpoint;
      store = {
        imports = [
          top.self.modules.service.etcd
          nodes.beta.system.services.etcd-app-client.idr.etcd.proxy.endpoints.${storeId}.module
        ];
        idr.mesh = {
          id = storeId;
          peers.${storeId} = {inherit psk;};
        };
        idr.etcd = {
          mode = "mesh";
          initialMembers = 3;
          clusterToken = "proxy-test";
          membership.password = public "public-test-root";
        };
      };
      member = unit: {
        imports = [store];
        idr.dataDirs.default.path = "/srv/${unit}";
      };
      grant.inbound.grpc = {
        proto = "tcp";
        port = 2379;
      };
      # Runs etcdctl as a local client in a namespace of its own.
      client = namespace: {
        idr.network.join = namespace;
        process.argv = [(lib.getExe' pkgs.coreutils "sleep") "infinity"];
        systemd.service.serviceConfig.DynamicUser = true;
      };
      machine = host: {
        imports = with top.self.modules.nixos; [mesh sops secrets systemd];
        environment.systemPackages = [pkgs.etcd pkgs.jq pkgs.wireguard-tools];
        networking.nftables.enable = true;
        idr.mesh = {
          enable = true;
          etcd.main = {
            ipv6Prefix = "fdb4:cb46:0ef1";
            leaseTTLSeconds = 12;
            username = "mesh-${host}";
            password = public "public-test-mesh-${host}";
          };
        };
      };
      rbac = top.idr-lib.meshRbac "main" (lib.mapAttrs (_: config: {inherit config;}) {inherit (nodes) alpha beta origin;});
    in {
      name = "etcd-proxy-service";
      globalTimeout = 15 * 60;
      requiredFeatures.kvm = hostPkgs.stdenv.hostPlatform.isLinux;
      imports = with top.self.modules.nixosTest; [disk-storage kvm-clock];

      nodes = {
        origin = {config, ...}: let
          member = config.system.services.origin.idr.etcd;
        in {
          imports = [(machine "origin") top.self.modules.nixos.etcd];
          # Both machines can exchange checks and admission, but a firewall
          # between alpha and the member refuses the actual WireGuard port.
          idr.network.physical.tables.fixture = ''
            chain incoming {
              type filter hook prerouting priority raw; policy accept;
              iifname "eth1" ip saddr 192.168.1.1 udp dport 61011 counter drop
              iifname "eth1" ip6 saddr 2001:db8:1::1 udp dport 61011 counter drop
            }
          '';
          idr.mesh.etcd.main.endpoints = {
            origin = member.clients.tablets.endpoint;
            # A member on another machine, which is down.
            spare.host =
              endpoint.host
              // {
                member = "spare";
                serverAddress = identity.address "main" "spare";
                addresses = [nodes.alpha.networking.primaryIPAddress];
                lan = null;
              };
          };
          idr.network.namespaces = {
            app = {};
            stranger = {};
          };
          system.services = {
            app = client "app";
            stranger = client "stranger";
            own = {
              imports = [proxy];
              idr.etcd.proxy.endpoints.origin = member.localEndpoint;
              idr.network.links.app = grant;
            };
            probe = {
              imports = [top.self.modules.service.mesh];
              idr.mesh.id = probeId;
              process.argv = [(lib.getExe' pkgs.coreutils "sleep") "infinity"];
              systemd.service.serviceConfig.DynamicUser = true;
            };
          };
          idr.connectivity.lan = {
            advertise = true;
            # RFC 8032 test key.
            publicKey = "11qYAYKxCrfVS/7TyWQHOg7hcvPapiMlrwIaaPcHURo=";
            identity.exec = "printf '%s\\n' '-----BEGIN PRIVATE KEY-----' MC4CAQAwBQYDK2VwBCIEIJ1hsZ3v/VpguoRK9JLsLMREScVpezJpGXA7rAMcrn9g '-----END PRIVATE KEY-----'";
          };
          idr.etcd.clusters.main.rbac = rbac // {rootPassword = public "public-test-root";};
          system.services.origin = {
            imports = [top.self.modules.service.etcd];
            idr.dataDirs.default.path = "/srv/host-store";
            idr.etcd = {
              mode = "host";
              name = "origin";
              cluster = "main";
              clusterToken = "proxy-host-test";
              clientNetwork = {
                privateKey = public "EBeCCcZG7ZoiNcVrKeMK/z7kBCu+AtI44PPdw1pc718=";
                publicKey = "ux8jp7IGMJlRw4SwkQhC82m5PBLhEXwktRdR3SE7u1c=";
              };
              clients.tablets = {inherit psk;};
            };
          };
        };
        alpha = {
          imports = [(machine "alpha")];
          idr.mesh.publicAddresses = ["192.0.2.11"];
          idr.mesh.etcd.main.endpoints.origin = endpoint;
          system.services.store-a = member "store-a";
          system.services.store-b = member "store-b";
        };
        beta = {config, ...}: {
          imports = [(machine "beta")];
          specialisation.moved.configuration.idr.connectivity.ipv6Prefix = movedPrefix;
          # Like a departing workload's ctl down, this socket request starts
          # netd after the switch has collected the running services.
          systemd.services.last-request = lib.mkIf (config.specialisation != {}) {
            wantedBy = ["multi-user.target"];
            after = ["idr-mesh-netd.socket"];
            serviceConfig = {
              Type = "oneshot";
              RemainAfterExit = true;
              ExecStop = "/etc/idr-mesh/bin/idr-mesh ctl apply etcd-app-client";
            };
          };
          idr.mesh.etcd.main.endpoints.origin = endpoint;
          idr.network.namespaces = {
            app = {};
            stranger = {};
          };
          system.services = {
            app = client "app";
            stranger = client "stranger";
            store-c = member "store-c";
            etcd-app-client = {
              imports = [proxy];
              idr.mesh.id = clientId;
              idr.etcd.proxy.endpoints.${storeId} = {inherit psk;};
              idr.network.links.app = grant;
            };
            direct = {
              imports = [proxy];
              idr.etcd.proxy.endpoints.origin = endpoint;
              idr.network.links.app = grant;
            };
          };
        };
      };

      defaults = {
        _module.args.inputs = top.inputs;
        virtualisation = {
          memorySize = lib.mkDefault 1536;
          cores = 2;
        };
        networking.useDHCP = false;
        networking.nftables.enable = true;
        idr.network.physical.enable = true;
        services.resolved.enable = true;
      };

      testScript = ''
        import ipaddress
        import json

        mesh_proxy = "idr-etcd-mesh-main"

        def etcd(user=None, endpoint="http://[::1]:2379"):
            login = f"--user={user}:public-test-{user} " if user else ""
            return f"etcdctl --endpoints={endpoint} --command-timeout=5s {login}"

        def inside(service, command):
            return f"nsenter --target $(systemctl show {service} -P MainPID) --mount --net -- {command}"

        def app(command, user=None, proxy="etcd-app-client", service="app"):
            return inside(service, etcd(user, f"http://{proxy}.link.idr:2379") + command)

        def same_namespace(machine, unit, name):
            machine.succeed(f"test /proc/$(systemctl show {unit} -P MainPID)/ns/net -ef /run/netns/idr-{name}")

        alpha.start()
        beta.start()

        with subtest("the mesh agent and its proxy start while etcd is down"):
            for machine in (alpha, beta):
                machine.wait_for_unit(f"{mesh_proxy}.service", timeout=120)
                machine.wait_for_unit("idr-mesh-agent.service", timeout=60)
                same_namespace(machine, "idr-mesh-agent", "idr-mesh-agent")
                same_namespace(machine, mesh_proxy, mesh_proxy)
            beta.wait_for_unit("direct.service", timeout=60)

        with subtest("the mesh comes up through the proxy once etcd runs"):
            origin.start()
            alpha.wait_until_succeeds("grep -F '192.0.2.11' /run/idr-connectivity/advert.json", timeout=20)
            origin.wait_for_unit("idr-etcd-rbac-main.service", timeout=90)
            origin.wait_for_unit("origin-clients.service", timeout=60)
            for machine, units in ((alpha, ["store-a", "store-b"]), (beta, ["store-c", "etcd-app-client"])):
                for unit in units:
                    machine.wait_until_succeeds(f"test -e /run/idr-mesh-agent/registered/{unit}", timeout=90)
                    machine.wait_for_unit(f"{unit}.service", timeout=120)

        with subtest("a working control port alone is insufficient"):
            origin.succeed("ip netns exec physical nft list chain inet fixture incoming | grep -E 'counter packets [1-9]'")
            for machine in (origin, alpha):
                machine.wait_until_succeeds(
                    """idr-connectivity status | jq -e 'any(.paths[]; .transport == "punched" and .available)'""",
                    timeout=30,
                )
            origin.succeed("ip netns exec physical nft flush chain inet fixture incoming")

        with subtest("an application uses the cluster with its own etcd account"):
            beta.wait_until_succeeds(app("endpoint health"), timeout=60)
            # Alpha's configured public address is unreachable on this LAN.
            beta.wait_until_succeeds(
                inside("etcd-app-client", "wg show idr-mesh endpoints") + " | grep -E 'fd88:2ace:31fb:|10[.]250[.]'",
                timeout=30,
            )
            for command in [
                "user add root --new-user-password=public-test-root",
                "user grant-role root root",
                "role add app",
                "role grant-permission --prefix app readwrite /app/",
                "user add app --new-user-password=public-test-app",
                "user grant-role app app",
                "auth enable",
            ]:
                beta.succeed(app(command))
            beta.succeed(app("put /app/item first", "app"))
            assert beta.succeed(app("get /app/item --print-value-only", "app")).strip() == "first"
            beta.succeed(app("put /other/item secret", "root"))
            for command, user in [("get /other/item", "app"), ("put /other/item changed", "app"), ("get /app/item", None)]:
                beta.fail(app(command, user))

        with subtest("members on one machine can commit without the remote voter"):
            beta.succeed("systemctl kill --kill-whom=all --signal=STOP store-c")
            try:
                alpha.wait_until_succeeds(inside("store-a", etcd("root") + "put /app/local committed"), timeout=30)
            finally:
                beta.succeed("systemctl kill --kill-whom=all --signal=CONT store-c")
            beta.wait_until_succeeds(app("get /app/local --print-value-only", "app") + " | grep -x committed", timeout=30)

        with subtest("host members are reached outside the mesh"):
            for unit in ("direct", mesh_proxy):
                beta.fail(f"grep -r . /run/idr-mesh-agent/registered/{unit}")
            origin.succeed("ip netns exec idr-etcd-main@origin " + etcd("root") + "put /idr/test direct")
            assert beta.succeed(app("get /idr/test --print-value-only", "root", "direct")).strip() == "direct"
            beta.fail(app("get /idr/test", None, "direct"))
            beta.fail(app("get /idr/test", "mesh-beta", "direct"))

        with subtest("the member's own machine reaches it over a local link"):
            origin.wait_until_succeeds("test -e /run/idr-mesh-agent/registered/probe", timeout=90)
            same_namespace(origin, "idr-mesh-agent", "idr-mesh-agent")
            same_namespace(origin, mesh_proxy, mesh_proxy)
            member = "ip netns exec idr-etcd-main@origin "
            assert origin.succeed(member + etcd("root") + "get --prefix --keys-only /idr/mesh/fdb4:cb46:0ef1/services/${probeId}/").strip()

            def interfaces(namespace):
                return {link["ifname"] for link in json.loads(origin.succeed(f"ip -n idr-{namespace} -j link show type wireguard")) if link}

            # Only the member on another machine is reached over WireGuard.
            assert interfaces(mesh_proxy) == {"${identity.clientInterface "main" "spare"}"}
            assert interfaces("own") == set()
            origin.fail("systemctl cat own-registration.service")
            peers = origin.succeed(member + "wg show ${identity.serverInterface "main" "origin"} peers").split()
            assert len(peers) == 3, peers

            assert origin.succeed(app("get /idr/test --print-value-only", "root", "own")).strip() == "direct"
            for user in (None, "mesh-origin"):
                origin.fail(app("get /idr/test", user, "own"))
            addresses = json.loads('${builtins.toJSON (lib.mapAttrs (_: address: address.ipv6) (lib.getAttrs ["etcd-main@origin" "idr-etcd-mesh-main" "own"] nodes.origin.idr.network.addresses))}')
            read = {name: etcd("root", f"http://[{address}]:2379") + "get /idr/test" for name, address in addresses.items()}
            for unit in ("own", mesh_proxy):
                origin.succeed(inside(unit, read["etcd-main@origin"]))
                origin.fail(member + read[unit])
            for command in read.values():
                for place in (command, "ip netns exec physical " + command, inside("stranger", command)):
                    origin.fail(place)
            origin.fail(inside("app", read["etcd-main@origin"]))

        with subtest("a lost translation table is repaired while the controller runs"):
            pid = beta.succeed("systemctl show -P MainPID idr-connectivity")
            beta.succeed("ip netns exec physical nft delete table inet idr_connectivity")
            beta.wait_until_succeeds("ip netns exec physical nft list map inet idr_connectivity out6 | grep -F 2001:db8:1::3", timeout=30)
            assert pid == beta.succeed("systemctl show -P MainPID idr-connectivity")
            assert beta.succeed(app("get /idr/test --print-value-only", "root", "direct")).strip() == "direct"

        with subtest("a conflicting machine cannot displace this host or its etcd peer"):
            def identity_of(machine):
                return json.loads(machine.succeed("cat /run/idr-connectivity/advert.json"))["identity"]

            def alias(key, prefix="fd88:2ace:31fb::/48"):
                subnet = ipaddress.IPv6Network(prefix)
                return str(ipaddress.IPv6Address(int(subnet.network_address) | int(key[:(128 - subnet.prefixlen) // 4], 16)))

            local_key, remote_key = identity_of(beta), identity_of(origin)
            addresses = "ip -n physical -j -6 addr show dev idr-connect"
            assigned = json.loads(beta.succeed(addresses))[0]["addr_info"]
            assert [(a["local"], a["prefixlen"]) for a in assigned if a.get("scope") == "global"] == [(alias(local_key), 48)], assigned
            fixture = "/run/idr-mesh-transport/collision.json"
            for key in (remote_key, local_key):
                # Advertise a different key with the same first 80 bits.
                other = f"{int(key, 16) ^ (1 << 175):064x}"
                advert = {"version": 1, "identity": other, "candidates": []}
                peer = {"transport": advert, "port": 30001, "localPort": 30001}
                inventory = json.dumps({"version": 1, "peers": [peer]})
                beta.succeed(f"umask 022; printf %s '{inventory}' > {fixture}.new", f"mv {fixture}.new {fixture}")
                beta.wait_until_succeeds(
                    f"""idr-connectivity status | jq -e '.lastAddressConflict.address == "{alias(key)}"'""", timeout=40)
                assert identity_of(beta) == local_key
                assert beta.succeed(app("get /idr/test --print-value-only", "root", "direct")).strip() == "direct"
            beta.succeed(f"rm {fixture}")

        with subtest("a prefix change moves a registered endpoint before releasing the old route"):
            device = "${identity.clientInterface "main" "origin"}"
            endpoint = inside("direct", f"wg show {device} endpoints")
            old = "fd50:1::/32"
            peer = beta.succeed(inside("direct", f"wg show {device} peers")).strip()
            # WireGuard keeps a peer's IPv6 endpoint after its last
            # introduction expires and the controller forgets it.
            beta.succeed(
                "systemctl stop direct-registration idr-connectivity",
                "rm /var/lib/private/idr-connectivity/routes.json",
                inside("direct", f"ip link set {device} down"),
                f"ip -n physical -6 addr del {alias(local_key)}/48 dev idr-connect",
                f"ip -n physical -6 addr add {alias(local_key, old)}/32 dev idr-connect nodad",
                inside("direct", f"wg set {device} peer {peer} endpoint [{alias(remote_key, old)}]:61011"),
            )
            assert f"[{alias(remote_key, old)}]:61011" in beta.succeed(endpoint)
            routes = "ip -n physical -6 route show dev idr-connect"
            assert old in beta.succeed(routes)
            beta.succeed("systemctl start idr-connectivity")
            beta.wait_until_succeeds(f"! {routes} | grep -F '{old}'", timeout=30)
            assert "fd88:2ace:31fb::/48" in beta.succeed(routes)
            assert f"[{alias(remote_key)}]:61011" in beta.succeed(endpoint)
            assert identity_of(beta) == local_key
            beta.succeed(inside("direct", f"ip link set {device} up"), "systemctl start direct-registration")
            beta.wait_until_succeeds(app("get /idr/test --print-value-only", "root", "direct") + " | grep -x direct", timeout=30)

        with subtest("one machine changes its transport prefix while both kinds of etcd stay in use"):
            subnet = "${movedPrefix}::/48"
            mesh_endpoints = inside("etcd-app-client", "wg show idr-mesh endpoints")
            mesh_key = identity_of(alpha)
            beta.wait_until_succeeds(mesh_endpoints + f" | grep -F '[{alias(mesh_key)}]:'", timeout=40)
            processes = "systemctl show -P MainPID idr-mesh-agent etcd-app-client direct"
            before = beta.succeed(processes)
            beta.succeed("systemctl is-active last-request", "systemctl stop idr-mesh-netd.service")
            beta.succeed("/run/booted-system/specialisation/moved/bin/switch-to-configuration test")
            beta.wait_until_succeeds(endpoint + f" | grep -F '[{alias(remote_key, subnet)}]:61011'", timeout=30)
            expected = f"[{alias(mesh_key, subnet)}]:"
            beta.wait_until_succeeds(mesh_endpoints + f" | grep -F '{expected}'", timeout=30)
            assert beta.succeed(processes) == before
            assert identity_of(beta) == local_key
            assigned = json.loads(beta.succeed(addresses))[0]["addr_info"]
            assert [a["local"] for a in assigned if a.get("scope") == "global"] == [alias(local_key, subnet)], assigned
            assert "fd88:2ace:31fb::/48" not in beta.succeed(routes)
            # A peer installed again from netd's stored state needs the
            # new prefix even without another update from the mesh agent.
            wg = next(line for line in beta.succeed(mesh_endpoints).splitlines() if expected in line)
            beta.succeed(inside("etcd-app-client", f"wg set idr-mesh peer {wg.split()[0]} remove"))
            assert wg not in beta.succeed(mesh_endpoints)
            beta.succeed("idr-mesh ctl apply etcd-app-client")
            assert wg in beta.succeed(mesh_endpoints)
            assert beta.succeed(app("get /idr/test --print-value-only", "root", "direct")).strip() == "direct"
            assert beta.succeed(app("get /app/item --print-value-only", "app")).strip() == "first"

        with subtest("an established session leaves a deprecated IPv6 source"):
            old, new = "2001:db8:1::2", "2001:db8:1::222"
            beta.succeed(
                f"ip -n physical -6 addr add {new}/64 dev eth1 nodad",
                f"ip -n physical -6 addr change {old}/64 dev eth1 preferred_lft 0",
            )
            origin.wait_until_succeeds(
                f"ip netns exec physical nft list map inet idr_connectivity in6 | grep -F '{new} '", timeout=30)
            origin.succeed(
                f"ip netns exec physical nft add rule inet fixture incoming ip6 saddr {old} udp dport 61011 drop",
                f"ip netns exec physical nft add rule inet fixture incoming ip6 saddr {new} udp dport 61011 counter",
            )
            assert beta.succeed(app("get /idr/test --print-value-only", "root", "direct")).strip() == "direct"
            origin.succeed("ip netns exec physical nft list chain inet fixture incoming | grep -E 'counter packets [1-9]'")

        with subtest("the server moves on the LAN without a DHCP reservation"):
            def aliases(physical):
                rows = json.loads(beta.succeed("cat /run/idr-connectivity/paths.json"))["paths"]
                return next((row["ipv4"], row["ipv6"]) for row in rows if row["physical"] == physical)

            before = aliases("2001:db8:1::3")
            origin.succeed(
                "ip -n physical addr add 192.168.1.218/24 dev eth1",
                "ip -n physical addr del ${nodes.origin.networking.primaryIPAddress}/24 dev eth1",
                "ip -n physical -6 addr del 2001:db8:1::3/64 dev eth1",
            )
            beta.wait_until_succeeds("grep -F 192.168.1.218 /run/idr-connectivity-lan/peers.json", timeout=60)
            beta.wait_until_succeeds("ip netns exec physical nft list map inet idr_connectivity out4 | grep 192.168.1.218", timeout=70)
            assert before == aliases("192.168.1.218")
            history = json.loads(beta.succeed("idr-connectivity status"))["recent"]
            assert {"lan/ipv6", "lan/ipv4"} <= {step["to"] for step in history}, history
            beta.wait_until_succeeds(app("get /idr/test --print-value-only", "root", "direct") + " | grep -x direct", timeout=60)
            assert beta.succeed(app("get /app/item --print-value-only", "app")).strip() == "first"

        with subtest("only linked namespaces reach a proxy"):
            for address in json.loads('${builtins.toJSON (map (unit: nodes.beta.idr.network.addresses.${unit}.ipv6) ["etcd-app-client" "direct" "idr-etcd-mesh-main"])}'):
                command = etcd("root", f"http://[{address}]:2379") + "get /idr/test"
                for place in (command, "ip netns exec physical " + command, inside("stranger", command)):
                    beta.fail(place)
            beta.fail(app("get /idr/test", "root", mesh_proxy))
            beta.fail(app("get /app/item", "app", service="stranger"))

        def upstream():
            peers = beta.succeed(inside("etcd-app-client", "ss -Hnt6 state established dport = :2379")).split()
            return {peer.rsplit(":", 1)[0].strip("[]") for peer in peers if peer.endswith("]:2379")}

        with subtest("the proxy moves to another member"):
            members = {
                json.loads(machine.succeed(inside(unit, "ip -j -6 address show dev idr-mesh")))[0]["addr_info"][0]["local"]: (machine, unit)
                for machine, unit in ((alpha, "store-a"), (alpha, "store-b"), (beta, "store-c"))
            }
            (before,) = upstream() & members.keys()
            machine, unit = members[before]
            machine.succeed(f"systemctl stop {unit}")
            beta.wait_until_succeeds(app("put /app/item second", "app"), timeout=30)
            assert before not in upstream()
            machine.succeed(f"systemctl start {unit}")
            beta.wait_until_succeeds(app("get /app/item --print-value-only", "app") + " | grep -x second", timeout=30)

        with subtest("a restart takes its turn through the private proxy"):
            beta.succeed("journalctl --cursor-file=/tmp/turns -u 'idr-mesh-turn@*'", f"systemctl restart {mesh_proxy}")
            beta.succeed("systemctl restart store-c", "systemctl is-active idr-mesh-agent")
            turns = beta.succeed("journalctl --cursor-file=/tmp/turns -u 'idr-mesh-turn@*' -o cat")
            assert "Deactivated successfully" in turns and "Failed with result" not in turns, turns
            beta.wait_until_succeeds(app("get /app/item --print-value-only", "app") + " | grep -x second", timeout=30)
      '';
    });
  };
}
