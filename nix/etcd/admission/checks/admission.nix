top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    guest = pkgs.pkgsLinux;
    identity = import ../identity.nix top;
    # These keys protect only public test data.
    keys = {
      member = "EBeCCcZG7ZoiNcVrKeMK/z7kBCu+AtI44PPdw1pc718=";
      app = "1PTVYqrcsOcRD1JzkwiHPOgUX2rAXq9zQL3VavabU88=";
      rotated = "3BJ2kmgDAy9iOJjUz+6Pke5kLtOYr9wkU16ebf7vYko=";
      spare = "CoXBZjj+B3xLZDgnI41E+pBMPspHqmN5ukTzz7hlvoE=";
      former = "+del4B8anh5/czCz7imeOW123RZEWiARrc65tvnFB1s=";
      trial = "hACULz6juefILBpZQwLTKkYaDNp3B49ugclxBECAVO0=";
    };
    key = name: {
      exec = "printf %s ${keys.${name}}";
      secrets = {};
    };
    publicKey = "ux8jp7IGMJlRw4SwkQhC82m5PBLhEXwktRdR3SE7u1c=";
    # A network of local VMs, and the machines' addresses in one workspace.
    vmNetwork = "fd42:8844:1234";
    workspace = "12ab34cd";
    machineIds = {
      alpha = "a1fa00000001";
      local = "10ca00000001";
    };
    vmAddress = name: "${vmNetwork}:12ab:34cd:${lib.concatStringsSep ":" (lib.genList (i: builtins.substring (4 * i) 4 machineIds.${name}) 3)}";
    inWorkspace = name: {
      idr.preset.base.id = machineIds.${name};
      networking.interfaces.eth1.ipv6.addresses = [
        {
          address = vmAddress name;
          prefixLength = 48;
        }
      ];
    };
    server = identity.serverInterface "main" "alpha";
    client = identity.clientInterface "main" "alpha";
    connection = group:
      identity.connection {
        cluster = "main";
        member = "alpha";
        inherit group publicKey;
      };
  in {
    checks.etcd-admission = pkgs.testers.runNixOSTest ({nodes, ...}: let
      groups = nodes.alpha.system.services.store.idr.etcd.clients;
      connect = endpoint: {
        imports = [top.self.modules.service.etcd-proxy];
        idr.etcd.proxy.endpoints.alpha = endpoint;
      };
      manual = {systemd.service.wantedBy = lib.mkOverride 900 [];};
      # Both machines run the same role.
      role = {
        system.services.proxy = connect groups.app.endpoint;
        system.services.spare = {imports = [(connect groups.spare.endpoint) manual];};
        specialisation.rotated.configuration.system.services.proxy.idr.etcd.proxy.endpoints.alpha =
          lib.mkForce nodes.alpha.specialisation.rotated.configuration.system.services.store.idr.etcd.clients.app.endpoint;
      };
    in {
      name = "etcd-admission";
      imports = with top.self.modules.nixosTest; [disk-storage kvm-clock];
      defaults = {
        imports =
          (with top.self.modules.nixos; [etcd sops secrets systemd qemu-host])
          ++ [
            (lib.modules.importApply ../../../telemetry/checks/collector.nix {inherit top;})
            # The base preset gives a machine its ID.
            {
              options.idr.preset.base.id = lib.mkOption {
                type = lib.types.nullOr lib.types.str;
                default = null;
              };
            }
          ];
        idr.qemu.networkPrefix = vmNetwork;
        _module.args.inputs = top.inputs;
        networking.useDHCP = false;
        networking.nftables.enable = true;
        environment.systemPackages = [guest.wireguard-tools guest.nftables guest.tcpdump guest.tcpreplay guest.curl];
      };
      nodes.alpha = {config, ...}: {
        imports = [(inWorkspace "alpha")];
        idr.network.physical.enable = true;
        # The datagrams that reach the member at its address as a VM.
        idr.network.namespaces.physical.nftables.tables.arrivals.content = ''
          counter workspace {}
          chain arriving {
            type filter hook prerouting priority raw; policy accept;
            meta l4proto udp ip6 daddr ${vmAddress "alpha"} counter name workspace
          }
        '';
        # The other machines exercise the same network without a receiver.
        systemd.services.receive-traces = let
          source = config.system.services.telemetry-collector.idr.telemetry.collector.inventory.sources.idr-connectivity-traces;
          receiver = guest.writers.writePython3 "receive-traces" {} ''
            import json
            import sys
            from http.server import BaseHTTPRequestHandler, HTTPServer


            class Receiver(BaseHTTPRequestHandler):
                def do_POST(self):
                    assert self.path == "/v1/traces"
                    length = int(self.headers["Content-Length"])
                    payload = json.loads(self.rfile.read(length))
                    for record in payload["resourceSpans"]:
                        for scope in record["scopeSpans"]:
                            for span in scope["spans"]:
                                print(span["name"], flush=True)
                    self.send_response(200)
                    self.end_headers()


            host, port = sys.argv[1].split(":")
            HTTPServer((host, int(port)), Receiver).serve_forever()
          '';
        in {
          wantedBy = ["multi-user.target"];
          after = ["telemetry-collector.service"];
          serviceConfig = {
            NetworkNamespacePath = "/run/netns/telemetry-collector";
            DynamicUser = true;
            ExecStart = "${receiver} ${source.otlp.http}";
          };
        };
        system.services.store = {
          imports = [top.self.modules.service.etcd];
          idr.dataDirs.default.path = "/srv/store";
          idr.etcd = {
            mode = "host";
            cluster = "main";
            name = "alpha";
            clusterToken = "admission-test";
            clientNetwork = {
              privateKey = key "member";
              inherit publicKey;
              addresses = [config.networking.primaryIPAddress config.networking.primaryIPv6Address];
            };
            clients = {
              app = {
                psk = key "app";
                previousPskSeconds = 60;
              };
              spare = {
                psk = key "spare";
                maxRegistrations = 1;
                idleSeconds = 200;
              };
              # The specialisation has none of its own.
              former = lib.mkIf (config.specialisation != {}) {psk = key "former";};
              trial = {
                psk = key "trial";
                confirmSeconds = 10;
              };
            };
          };
        };
        specialisation.rotated.configuration.system.services.store.idr.etcd.clients.app.psk = lib.mkForce (key "rotated");
      };
      nodes.beta = {
        imports = [role];
        idr.network.physical.enable = true;
        system.services.former = connect groups.former.endpoint;
        # Without the group's key. idr.connectivity finds it no way to the
        # member, so it gets the one that the machine has through another group.
        system.services.stranger = {
          imports = [
            (connect {host = groups.trial.endpoint.host // {psk = key "former";};})
            manual
          ];
        };
        systemd.services.stranger-registration.serviceConfig.BindReadOnlyPaths = ["/run/forged:/run/idr-connectivity"];
      };
      # The role as a local VM.
      nodes.local = {
        imports = [role (inWorkspace "local")];
        idr.network.physical.enable = true;
        virtualisation.credentials."idr.workspace-id" = {
          mechanism = "fw_cfg";
          text = workspace;
        };
      };
      # Its uplinks stay in the root namespace.
      nodes.gamma = {
        imports = [role];
        system.services.trial = {imports = [(connect groups.trial.endpoint) manual];};
      };
      testScript = ''
        import base64
        import json
        import re
        import shlex

        ip = "${groups.app.endpoint.host.serverAddress}"
        raft = 1023
        members = {"alpha": alpha, "beta": beta, "gamma": gamma}

        def inside(namespace, command):
            return f"ip netns exec idr-{namespace} {command}"

        # Through the machine's proxy.
        def etcdctl(command, service="proxy"):
            return inside(service, f"${lib.getExe' guest.etcd "etcdctl"} --endpoints=http://[::1]:2379 --command-timeout=4s {command}")

        def server(command):
            return alpha.succeed(inside("etcd-main@alpha", command))

        # The server's peers, each with its preshared key.
        def peers():
            return dict(line.split() for line in server("wg show ${server} preshared-keys").splitlines())

        def identity(machine, service="proxy"):
            return machine.succeed(inside(service, "wg show ${client} public-key")).strip()

        def registered(machine, service="proxy"):
            return identity(machine, service) in peers()

        def reaches(machine, service="proxy", timeout=60):
            machine.wait_until_succeeds(etcdctl("endpoint health", service), timeout=timeout)
            assert registered(machine, service)

        def removed(key, timeout):
            alpha.wait_until_fails(inside("etcd-main@alpha", "wg show ${server} peers") + f" | grep -F {shlex.quote(key)}", timeout=timeout)

        def dropped(reason):
            text = alpha.succeed("cat /run/idr-store-clients/registration.prom")
            pattern = rf'^idr_etcd_admission_dropped_total\{{[^}}]*reason="{reason}"[^}}]*\}} (\S+)$'
            return sum(float(value) for value in re.findall(pattern, text, re.M))

        # The stable addresses at which a machine reaches the member.
        def paths(machine):
            return json.loads(machine.succeed("cat /run/idr-connectivity/peers.json"))["peers"]

        def switch(machine):
            machine.succeed("/run/booted-system/specialisation/rotated/bin/switch-to-configuration test")

        # The rules of a client's or a member's namespace, without the daemon that restores them.
        def unfiltered(machine, namespace, table):
            machine.succeed("systemctl kill --signal=SIGSTOP idr-networkd", inside(namespace, f"nft delete table inet {table}"))

        def filtered(machine, namespace, table):
            machine.succeed("systemctl kill --signal=SIGCONT idr-networkd")
            machine.wait_until_succeeds(inside(namespace, f"nft list table inet {table}"), timeout=40)

        def get(url):
            return f"curl --globoff --silent --show-error --max-time 2 {url}"

        start_all()
        with subtest("replicas of one role reach etcd with keys of their own"):
            for machine in (beta, gamma):
                reaches(machine, timeout=120)
            reaches(beta, "former")
            assert identity(beta) != identity(gamma)
            beta.succeed(etcdctl("put sample first"))
            assert gamma.succeed(etcdctl("get sample --print-value-only")).strip() == "first"
            beta.succeed("systemd-run --unit=watch " + etcdctl("watch sample").replace(" --command-timeout=4s", ""))
            sockets = inside("proxy", f"ss -Htn state established dst [{ip}]:2379") + " | awk '{print $3}'"
            beta.wait_until_succeeds(sockets + " | grep .", timeout=10)
            watching = beta.succeed(sockets)
            beta.succeed("systemctl is-active watch")

        with subtest("a local VM finds the member in its workspace"):
            def arrived():
                listed = json.loads(alpha.succeed("ip netns exec physical nft -j list counter inet arrivals workspace"))
                return next(entry["counter"]["packets"] for entry in listed["nftables"] if "counter" in entry)

            assert "${groups.app.endpoint.host.workspaceAddress}" == "${vmNetwork}:0:0:a1fa:0000:0001"
            reaches(local, timeout=120)
            local.succeed(etcdctl("get sample --print-value-only") + " | grep -x first")
            assert arrived() > 0
            local.shutdown()

        with subtest("a group takes no more replicas than its limit"):
            beta.succeed("systemctl start spare")
            reaches(beta, "spare")
            departed = identity(beta, "spare")
            gamma.succeed("systemctl start spare")
            gamma.wait_until_succeeds("journalctl -u spare-registration | grep 'alpha: refused'", timeout=30)
            assert not registered(gamma, "spare")
            # As a machine that is gone, it says nothing to the server.
            beta.succeed("systemctl stop spare spare-registration spare-registration-interface")
            beta.fail(inside("spare", "ip link show dev ${client}"))
            assert departed in peers()

        with subtest("the programs keep only the capability to manage WireGuard"):
            for machine, unit in [(alpha, "store-clients"), (beta, "proxy-registration")]:
                status = machine.succeed(f"cat /proc/$(systemctl show {unit} -P MainPID)/status")
                for kind in ("CapEff", "CapPrm", "CapAmb", "CapInh"):
                    assert [int(value, 16) for value in re.findall(rf"{kind}:\s+(\S+)", status)] == [1 << 12], status
                assert re.findall(r"Uid:\s+(\d+)", status) != ["0"]

        with subtest("restarts of both programs keep keys, peers and connections"):
            before = peers()
            handshakes = server("wg show ${server} latest-handshakes")
            alpha.succeed("systemctl restart store-clients")
            beta.succeed("systemctl restart proxy-registration")
            assert peers() == before and server("wg show ${server} latest-handshakes") == handshakes
            reaches(beta, timeout=10)

        with subtest("a deployment rotates a key and revokes a group"):
            retired = identity(beta, "former")
            old = peers()[identity(gamma)]
            switch(alpha)
            alpha.wait_until_succeeds("systemctl is-active store-clients", timeout=20)
            removed(retired, timeout=20)
            beta.fail(etcdctl("endpoint health", "former"))
            # The clients still hold the previous key, and register with it.
            assert peers()[identity(beta)] == old
            beta.succeed("systemctl restart proxy-registration")
            beta.wait_until_succeeds("grep 'attempts_total.*\"registered\"' /run/idr-proxy-registration/registration.prom", timeout=30)
            reaches(beta, timeout=10)

        with subtest("clients take the new key, and the old one ends"):
            switch(beta)
            preshared = inside("etcd-main@alpha", "wg show ${server} preshared-keys")
            alpha.wait_until_succeeds(preshared + f" | grep -F {shlex.quote(identity(beta))} | grep -vF {shlex.quote(old)}", timeout=60)
            alpha.wait_until_fails(preshared + f" | grep -F {shlex.quote(old)}", timeout=90)
            gamma.fail(etcdctl("endpoint health"))
            gamma.wait_until_succeeds("journalctl -u proxy-registration | grep 'alpha: unanswered'", timeout=60)
            switch(gamma)
            reaches(gamma)
            reaches(beta)

        with subtest("the tunnel carries only etcd's client port, in one direction"):
            other = json.loads(server("ip -j -6 address show scope global"))
            other = next(a["local"] for link in other if link["ifname"] != "${server}" for a in link["addr_info"])
            back, neighbour = (
                machine.succeed(inside("proxy", "ip -o -6 address show dev ${client} scope global")).split()[3].split("/")[0]
                for machine in (beta, gamma)
            )
            server(get(f"http://[{ip}]:{raft}/version"))
            server(get(f"http://[{other}]:2379/version"))
            beta.succeed(inside("proxy", get(f"http://[{back}]:2379/proxy/metrics")))
            # Each end holds without the other's rules. First a client that routes all it likes into the tunnel.
            unfiltered(beta, "proxy", "etcd_members")
            beta.succeed(
                inside("proxy", "wg set ${client} peer ${publicKey} allowed-ips ::/0"),
                inside("proxy", f"ip -6 route replace {other} dev ${client}"),
                inside("proxy", get(f"http://[{ip}]:2379/version")),
            )
            for refused in (f"[{ip}]:{raft}", f"[{other}]:{raft}", f"[{other}]:2379", f"[{neighbour}]:2379"):
                beta.fail(inside("proxy", get(f"http://{refused}/version")))
            beta.succeed(
                inside("proxy", f"ip -6 route del {other} dev ${client}"),
                inside("proxy", f"wg set ${client} peer ${publicKey} allowed-ips {ip}/128"),
            )
            filtered(beta, "proxy", "etcd_members")
            unfiltered(alpha, "etcd-main@alpha", "etcd_clients")
            alpha.fail(inside("etcd-main@alpha", get(f"http://[{back}]:2379/proxy/metrics")))
            beta.fail(inside("proxy", get(f"http://[{ip}]:{raft}/version")))
            filtered(alpha, "etcd-main@alpha", "etcd_clients")

        with subtest("only a proof with the group's key adds a peer"):
            before = peers()
            listed = paths(beta)
            assert "${connection "trial"}" not in listed
            forged = {"version": 1, "peers": {"${connection "trial"}": listed["${connection "app"}"]}}
            beta.succeed("mkdir -p /run/forged", f"echo {shlex.quote(json.dumps(forged))} > /run/forged/peers.json")
            unauthenticated = dropped("unauthenticated")
            beta.succeed("systemctl start stranger")
            beta.wait_until_succeeds("journalctl -u stranger-registration | grep 'alpha: unanswered'", timeout=30)
            retry(lambda _: dropped("unauthenticated") > unauthenticated, timeout_seconds=20)
            assert peers() == before
            beta.succeed("systemctl stop stranger stranger-registration")

        with subtest("a peer without a handshake expires, and a replay does not bring it back"):
            # Prevent the handshake locally before the transport observes it.
            # A network outage would move the path away from the address
            # and port of the captured request before it can be replayed.
            gamma.succeed(
                "nft add table inet cut",
                "nft 'add chain inet cut output { type filter hook output priority raw; }'",
                "nft add rule inet cut output udp dport 61011 drop",
                "systemd-run --unit=capture ${lib.getExe guest.tcpdump} --immediate-mode -U -i eth1 -w /tmp/registration.pcap udp dst port 61012",
            )
            gamma.wait_until_succeeds("test -s /tmp/registration.pcap", timeout=10)
            gamma.succeed("systemctl start trial")
            unconfirmed = identity(gamma, "trial")
            alpha.wait_until_succeeds(inside("etcd-main@alpha", "wg show ${server} peers") + f" | grep -F {shlex.quote(unconfirmed)}", timeout=20)
            # Its proof: version 1, kind 3, the group and the key.
            proof = rb"\x01\x03.{16}" + re.escape(base64.b64decode(unconfirmed))
            retry(lambda _: re.search(proof, base64.b64decode(gamma.succeed("base64 -w0 /tmp/registration.pcap")), re.S) is not None, timeout_seconds=10)
            gamma.succeed("systemctl stop trial trial-registration capture")
            removed(unconfirmed, timeout=30)
            unproven = dropped("unproven")
            before = peers()
            gamma.succeed("tcpreplay-edit --fixcsum --topspeed -i eth1 /tmp/registration.pcap")
            retry(lambda _: dropped("unproven") > unproven, timeout_seconds=20)
            assert peers() == before
            gamma.succeed("nft delete table inet cut", "systemctl start trial")
            reaches(gamma, "trial")
            assert identity(gamma, "trial") == unconfirmed

        with subtest("a client follows the member to another address"):
            before = identity(beta)
            [address] = paths(beta)["${connection "app"}"]
            beta.succeed(inside("proxy", f"wg show ${client} endpoints | grep -F '[{address}]:61011'"))
            alpha.succeed("ip -n physical -6 address del ${nodes.alpha.networking.primaryIPv6Address}/64 dev eth1")
            beta.wait_until_succeeds(inside("proxy", "wg show ${client} endpoints") + " | grep -F ${nodes.beta.idr.connectivity.ipv4Prefix}.", timeout=40)
            reaches(beta, timeout=20)
            assert identity(beta) == before
            server("wg show ${server} endpoints" + f" | grep -F {shlex.quote(before)} | grep -F ${nodes.alpha.idr.connectivity.ipv4Prefix}.")

        with subtest("discovery continues while a network acknowledgement is delayed"):
            def pending():
                return json.loads(beta.succeed("idr-connectivity status"))["networkPending"]

            def settled(_):
                published = json.loads(beta.succeed("cat /run/idr-connectivity/paths.json"))
                ack = json.loads(beta.succeed("cat /run/idr-network/connectivity.json"))
                return published["generation"] == ack["generation"] and not pending()

            retry(settled, timeout_seconds=20)
            beta.succeed("systemctl kill --signal=STOP idr-networkd")
            try:
                alpha.succeed("ip -n physical -6 address add ${nodes.alpha.networking.primaryIPv6Address}/64 dev eth1 nodad")
                retry(lambda _: pending() and paths(beta)["${connection "app"}"] == [address], timeout_seconds=45)
            finally:
                beta.succeed("systemctl kill --signal=CONT idr-networkd")
            retry(settled, timeout_seconds=30)
            reaches(beta, timeout=20)
            assert identity(beta) == before

        with subtest("the connection from the start is still there"):
            gamma.wait_until_succeeds(etcdctl("put sample last"), timeout=20)
            beta.wait_until_succeeds("journalctl -u watch -o cat | grep -x last", timeout=20)
            assert set(watching.split()) <= set(beta.succeed(sockets).split())

        with subtest("the collector receives changes and traffic measurements"):
            for name in ["handover", "update_firewall", "update_mtu"]:
                alpha.succeed(f"journalctl -u receive-traces -o cat | grep -Fx connectivity.{name}")
            alpha.succeed(
                "grep -E '^idr_connectivity_traffic_packets_total.* [1-9]' /run/idr-telemetry/files/idr-connectivity/connectivity.prom",
                "grep -E '^idr_connectivity_trace_spans_sent_total [1-9]' /run/idr-telemetry/files/idr-connectivity/connectivity.prom",
            )

        with subtest("a replica that is gone makes room for another"):
            removed(departed, timeout=240)
            reaches(gamma, "spare")

        with subtest("no key reaches a log"):
            private = [machine.succeed(inside("proxy", "wg show ${client} private-key")).strip() for machine in (beta, gamma)]
            for machine in members.values():
                for secret in private + json.loads('${builtins.toJSON (lib.attrValues keys)}') + list(peers().values()):
                    machine.fail(f"journalctl -b -o cat | grep -vF 'executing command' | grep -F -- {shlex.quote(secret)}")
      '';
    });
  };
}
