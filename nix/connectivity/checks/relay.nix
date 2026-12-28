# Two machines behind NATs of their own, with kernel WireGuard between them
# and two connectivity servers on the simulated internet: a punched
# path, what replaces it as a network blocks more, the way back, and the loss
# of the server.
top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    guest = pkgs.pkgsLinux;
    domain = "connectivity.test";
    relayDomain = "relay.test";
    server = "203.0.113.1";
    port = 30001;
    setupPort = 30002;
    tokens = ../../testing/fixtures/runtime-secrets;
    # Public test fixtures. The derivation keeps the authority's key.
    pki = guest.runCommand "connectivity-relay-pki" {nativeBuildInputs = [guest.openssl];} ''
      mkdir $out
      openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout ca.key -out $out/ca.pem -subj /CN=authority -days 3650
      openssl req -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout $out/server.key -out server.csr -subj /CN=${domain}
      openssl x509 -req -in server.csr -CA $out/ca.pem -CAkey ca.key -CAcreateserial -days 3650 -out $out/server.pem -extfile <(echo subjectAltName=DNS:${domain},DNS:${relayDomain})
    '';
    address = value: {
      ipv4.addresses = lib.mkForce [
        {
          address = value;
          prefixLength = 24;
        }
      ];
    };
    # A different secret for each name, from the encrypted fixture.
    derived = config: name: {
      secrets.TOKEN = config.idr.secrets.api-token;
      exec = ''printf %s "${name} $TOKEN" | sha256sum | cut -d ' ' -f 1'';
    };
    decryption = {
      imports = with top.self.modules.nixos; [secrets sops];
      sops = {
        age.keyFile = "/etc/test-age-key";
        age.sshKeyPaths = [];
        gnupg.sshKeyPaths = [];
        useSystemdActivation = true;
      };
      environment.etc.test-age-key = {
        source = tokens + "/key.txt";
        mode = "0400";
      };
      idr.secrets.api-token = {
        sopsFile = tokens + "/initial.enc.json";
        format = "json";
        key = "api_token";
      };
    };
    gateway = lan: public: {
      virtualisation.vlans = [1 lan];
      networking = {
        useDHCP = false;
        interfaces.eth1 = address public;
        interfaces.eth2 = address "192.168.${toString lan}.1";
        nat = {
          enable = true;
          internalInterfaces = ["eth2"];
          externalInterface = "eth1";
        };
        nftables = {
          enable = true;
          # What leaves for the internet, by its way to the other machine.
          tables.wire = {
            family = "inet";
            content = ''
              counter direct {}
              counter relay_UDP {}
              counter relay_DTLS {}
              counter backup_stun {}
              counter backup_nats {}
              counter backup_turn {}
              counter backup_TLS {}
              chain leaving {
                type filter hook postrouting priority 300; policy accept;
                oifname != "eth1" return
                # Encrypted WireGuard data behind the two original ports.
                ip daddr != ${server} udp length > 12 @th,64,16 ${toString port} @th,96,32 0x04000000 counter name direct
                ip daddr ${server} udp dport 3478 counter name relay_UDP
                ip daddr ${server} udp dport 5349 counter name relay_DTLS
                ip daddr ${server} udp dport 3479 ct original proto-src 61009 counter name backup_stun
                ip daddr ${server} tcp dport 4223 counter name backup_nats
                ip daddr ${server} udp dport {3479, 5350} ct original proto-src != 61009 counter name backup_turn
                ip daddr ${server} tcp dport 5350 counter name backup_TLS
              }
            '';
          };
        };
      };
    };
    behindNat = lan: host: {config, ...}: {
      imports = [top.self.modules.nixos.connectivity decryption];
      virtualisation.vlans = [lan];
      boot.kernelModules = ["wireguard"];
      environment.systemPackages = [guest.wireguard-tools];
      networking = {
        useDHCP = false;
        interfaces.eth1 = address "192.168.${toString lan}.${toString host}";
        defaultGateway = {
          address = "192.168.${toString lan}.1";
          interface = "eth1";
        };
        hosts.${server} = [domain relayDomain];
        nftables.enable = true;
      };
      idr.secrets.demo-psk = derived config "demo";
      # Boot the machines together, but count failover traffic only once
      # both servers are ready to accept the very first connection.
      systemd.services.idr-connectivity.environment.XDG_CONFIG_HOME = "/run/idr-connectivity";
      systemd.services.idr-connectivity.environment.IDR_CONNECTIVITY_METRICS = "/run/idr-connectivity/metrics.prom";
      systemd.services.idr-connectivity.serviceConfig.ExecStartPre = guest.writers.writeNu "wait-for-servers" ''
        while not ("/run/servers-ready" | path exists) { sleep 200ms }
      '';
      idr.network = {
        physical.enable = true;
        wireguardMTU.interfaces.tunnel = {
          interface = "wg0";
          fallbackMTU = 1420;
        };
      };
      idr.connectivity.enable = true;
    };
    machine = lan: group: {nodes, ...}: {
      imports = [(behindNat lan 2)];
      idr.connectivity = let
        client = name: nodes.server.system.services.${name}.idr.connectivity.clients.${group};
        primary = client "connectivity";
        spare = client "backup";
      in
        lib.mkMerge [
          {
            stun.backup = spare.endpoints.stun;
            turn.backup =
              if group == "alpha"
              then spare.endpoints.turn
              else {
                inherit (spare.endpoints.turn) port tlsPort caFile password;
                domain = relayDomain;
                realm = domain;
                username = "beta-a";
              };
            nats.backup = spare.endpoints.nats;
            stun.default.priority = 10;
            turn.default.priority = 10;
            nats.default.priority = 10;
          }
          (
            if group == "alpha"
            then {server = primary.endpoint;}
            else {
              stun.default = {inherit domain;};
              turn.default = primary.endpoints.turn;
              nats.default = primary.endpoints.nats;
            }
          )
        ];
    };
    serverNode = services: {config, ...}: {
      imports = [top.self.modules.nixos.connectivity-server decryption];
      networking = {
        useDHCP = false;
        interfaces.eth1 = address server;
        nftables.enable = true;
        firewall.filterForward = true;
      };
      idr.network = {
        physical.enable = true;
        # The gateway's namespace names one, which nothing asks here.
        dns.nameservers = ["203.0.113.254"];
      };
      idr.secrets = {
        tls-cert.exec = "cat ${pki}/server.pem";
        tls-key.exec = "cat ${pki}/server.key";
      };
      system.services = lib.genAttrs services (name: {
        imports = [top.self.modules.service.connectivity-server];
        idr.connectivity = {
          inherit domain;
          port =
            if name == "backup"
            then 3479
            else 3478;
          tlsPort =
            if name == "backup"
            then 5350
            else 5349;
          natsPort =
            if name == "backup"
            then 4223
            else 4222;
          certificate = {
            cert = config.idr.secrets.tls-cert;
            certKey = config.idr.secrets.tls-key;
          };
          caFile = "${pki}/ca.pem";
          public.sources = top.idr-lib.allNetworks;
          clients = lib.genAttrs ["alpha" "beta"] (group: {
            natsPassword = derived config "${name} ${group} nats";
            turnPassword = derived config "${name} ${group} turn";
          });
        };
      });
    };
  in {
    checks.connectivity-dht = pkgs.testers.runNixOSTest (import ./dht.nix {
      inherit top guest lib server domain port behindNat gateway serverNode;
    });
    checks.connectivity-relay = pkgs.testers.runNixOSTest {
      name = "connectivity-relay";
      globalTimeout = 15 * 60;
      defaults._module.args.inputs = top.inputs;

      nodes = {
        server = serverNode ["connectivity" "backup"];
        east = gateway 2 "203.0.113.2";
        west = gateway 3 "203.0.113.3";

        alpha = {config, ...}: {
          imports = [(machine 2 "alpha")];
          idr.connectivity.publish.demo = {
            psk = config.idr.secrets.demo-psk;
            ports = [port];
            setupPorts = [setupPort];
          };
          networking.firewall.interfaces.wg0.allowedTCPPorts = [8080];
          systemd.services.files = {
            wantedBy = ["multi-user.target"];
            serviceConfig = {
              ExecStart = "${lib.getExe guest.busybox} httpd -f -p [::]:8080 -h /run/files";
              RuntimeDirectory = "files";
            };
          };
        };

        beta = {config, ...}: {
          imports = [(machine 3 "beta")];
          idr.connectivity.peers.demo = {
            psk = config.idr.secrets.demo-psk;
            ports = [port];
            setupPorts = [setupPort];
          };
        };
      };

      testScript = ''
        import json
        import time

        SIZE = 8 * 1024 * 1024
        ends = [alpha, beta]
        gateways = [east, west]

        def status(machine):
            return json.loads(machine.succeed("idr-connectivity status"))

        def diagnose(machine):
            return json.loads(machine.succeed("idr-connectivity diagnose --json"))["diagnostics"]

        def wait_path(transport, relays, timeout):
            """Both machines use the path, and hold a relay of one of the kinds."""
            def settled(_):
                states = [status(machine) for machine in ends]
                return all(
                    [(path["transport"], path["available"]) for path in state["paths"]] == [(transport, True)]
                    and state["relay"] in relays
                    for state in states
                )
            retry(settled, timeout_seconds=timeout)

        def sent():
            listed = json.loads(east.succeed("nft -j list counters table inet wire"))["nftables"]
            return {entry["counter"]["name"]: entry["counter"]["bytes"] for entry in listed if "counter" in entry}

        def download():
            """The ways that carried a whole file from alpha over WireGuard."""
            before = sent()
            received = beta.succeed("curl --fail --silent --show-error --max-time 90 http://[fd10::1]:8080/data | sha256sum")
            assert received == digest, received
            after = sent()
            return {way for way in after if after[way] - before[way] >= SIZE}

        def block(rule):
            for gateway in gateways:
                gateway.succeed(
                    "nft add table inet outage",
                    "nft 'add chain inet outage forward { type filter hook forward priority 0; policy accept; }'",
                    f"nft add rule inet outage forward {rule} drop",
                )

        start_all()
        for service in ["connectivity", "backup"]:
            server.wait_for_unit(f"{service}.service")
            # The supervisor starts before its first generation takes traffic.
            server.wait_until_succeeds(f"""grep -F '"state":"current"' /run/idr-coturn-{service}-turn/status.json""", timeout=60)
        for machine in ends:
            machine.succeed("touch /run/servers-ready")
        for machine in ends:
            machine.wait_for_unit("idr-connectivity.service")
            machine.wait_for_unit("idr-networkd.service")

        with subtest("two machines behind NATs punch a path and need no relay"):
            for machine in ends:
                machine.wait_until_succeeds("test -e /run/idr-connectivity/status.json", timeout=30)
            wait_path("punched", [None], 90)
            for machine in ends:
                state = status(machine)
                assert state["natsServer"] == state["stunServers"]["ipv4"] == "default", state
            assert all(n == 0 for k, n in sent().items() if k.startswith("backup_"))

        with subtest("WireGuard between their stable addresses uses it"):
            alpha.succeed(f"head -c {SIZE} /dev/urandom > /run/files/data")
            digest = alpha.succeed("sha256sum < /run/files/data")
            keys = [machine.succeed("umask 077 && wg genkey | tee /run/wg.key | wg pubkey").strip() for machine in ends]
            [endpoint] = json.loads(beta.succeed("cat /run/idr-connectivity/peers.json"))["peers"]["demo"]
            endpoint = f"[{endpoint}]" if ":" in endpoint else endpoint
            # The second tunnel keeps the setup port answering independently.
            for n, port in enumerate([${toString port}, ${toString setupPort}]):
                for machine, own, peer in [
                    (alpha, 1, f"listen-port {port} peer {keys[1]} allowed-ips fd1{n}::2/128"),
                    (beta, 2, f"peer {keys[0]} allowed-ips fd1{n}::1/128 endpoint {endpoint}:{port} persistent-keepalive 25"),
                ]:
                    machine.succeed(
                        # Its UDP socket stays where it was made.
                        f"ip -n physical link add wg{n} type wireguard",
                        f"ip -n physical link set wg{n} netns 1",
                        f"ip address add fd1{n}::{own}/64 dev wg{n} nodad",
                        f"wg set wg{n} private-key /run/wg.key {peer}",
                        f"ip link set wg{n} mtu 1420 up",
                    )
                beta.wait_until_succeeds(f"ping -c 1 -W 1 fd1{n}::1", timeout=20)
                beta.succeed(f"systemd-run --unit=traffic-{n} ping -i 0.5 fd1{n}::1")
            assert download() == {"direct"}

        with subtest("losing the preferred broker leaves the punched path working"):
            server.succeed("systemctl stop connectivity.service")
            retry(lambda _: all(status(m)["natsServer"] == "backup" for m in ends), timeout_seconds=30)
            assert download() == {"direct"}

        with subtest("a new gateway gives the primary STUN server a public but unusable mapping"):
            # Both addresses stay assigned. Only the port seen by the
            # second STUN server also accepts traffic from the peer.
            links = [(alpha, east, 2), (beta, west, 3)]
            for machine, gateway, lan in links:
                public = f"203.0.113.{lan}"
                gateway.succeed(
                    f"ip addr add 192.168.{lan}.253/24 dev eth2",
                    "nft add table ip split",
                    "nft 'add chain ip split outgoing { type nat hook postrouting priority srcnat - 5; }'",
                    f"nft add rule ip split outgoing oifname eth1 udp sport 61009 udp dport 3478 snat to {public}:4930{lan}",
                    f"nft add rule ip split outgoing oifname eth1 udp sport 61009 snat to {public}:4920{lan}",
                    "nft 'add chain ip split incoming { type filter hook prerouting priority -105; }'",
                    f"nft add rule ip split incoming iifname eth1 ip saddr != ${server} udp dport {{ 61009, 4930{lan} }} drop",
                    "${lib.getExe' guest.conntrack-tools "conntrack"} -D -p udp --orig-port-src 61009",
                )
            for machine, _, lan in links:
                machine.succeed(f"ip -n physical route replace default via 192.168.{lan}.253 dev eth1")
            for machine, _, lan in links:
                machine.wait_until_succeeds(f"grep -F '4930{lan}' /run/idr-connectivity/advert.json", timeout=10)
            for machine, _, lan in links:
                machine.wait_until_succeeds(f"grep -F '4920{5-lan}' /run/idr-connectivity/paths.json", timeout=45)
                assert status(machine)["stunServers"]["ipv4"] == "default"
                assert any(d["detail"] == "GatewayChanged" for d in diagnose(machine))
                machine.succeed("idr-connectivity diagnose | grep -F 'additional mapping from backup'")
            wait_path("punched", [None], 20)
            assert sent()["backup_stun"] > 0
            assert download() == {"direct"}
            for machine, gateway, lan in links:
                gateway.succeed("nft delete table ip split",
                                "${lib.getExe' guest.conntrack-tools "conntrack"} -D -p udp --orig-port-src 61009")
                machine.succeed(f"ip -n physical route replace default via 192.168.{lan}.1 dev eth1")
            for machine in ends:
                machine.wait_until_succeeds("grep -F '61009' /run/idr-connectivity/paths.json", timeout=20)
            wait_path("punched", [None], 20)

        with subtest("the backup STUN server discovers a new mapping over the same uplink"):
            # Only Beta loses its preferred STUN server. The new mapping
            # must reach Alpha over the replacement broker.
            west.succeed(
                "nft add table inet nostun",
                "nft 'add chain inet nostun forward { type filter hook forward priority 0; policy accept; }'",
                "nft add rule inet nostun forward udp sport 61009 udp dport 3478 drop",
            )
            west.succeed(
                "nft add table ip rebound",
                "nft 'add chain ip rebound outgoing { type nat hook postrouting priority srcnat - 5; }'",
                "nft add rule ip rebound outgoing oifname eth1 udp sport 61009 snat to 203.0.113.3:49101",
                "${lib.getExe' guest.conntrack-tools "conntrack"} -D -p udp --orig-port-src 61009",
            )
            alpha.wait_until_succeeds("grep -F '\"port\":49101' /run/idr-connectivity/paths.json", timeout=35)
            wait_path("punched", [None], 15)
            retry(lambda _: status(beta)["stunServers"]["ipv4"] == "backup", timeout_seconds=60)
            assert status(alpha)["stunServers"]["ipv4"] == "default"
            beta.wait_until_succeeds("ping -c 1 -W 1 fd10::1", timeout=10)

        with subtest("the server relays over UDP when checks and setup still work but data is lost"):
            # Only the data port, in either direction of the shared UDP frame.
            for offset in (64, 80):
                block(f"iifname eth2 ip daddr != ${server} meta l4proto udp @th,{offset},16 ${toString port}")
            beta.fail("ping -c 1 -W 1 fd10::1")
            beta.succeed("ping -c 1 -W 1 fd11::1")
            wait_path("relay", ["UDP", "DTLS"], 90)
            assert all(status(m)["turnServer"] == "default" for m in ends)
            assert sent()["backup_turn"] == sent()["backup_TLS"] == 0
            relayed_at = time.monotonic()
            ways = download()
            assert len(ways) == 1 and ways <= {"relay_UDP", "relay_DTLS"}, ways

        with subtest("the backup relays over TLS after the first relay and UDP are lost"):
            # Allow allocation on the replacement but withhold the
            # round trip that proves which peer owns the new channel.
            nft = "ip netns exec idr-backup-turn nft"
            server.succeed(
                f"{nft} add table inet hold",
                f"{nft} 'add chain inet hold output {{ type filter hook output priority 0; }}'",
                f"{nft} add rule inet hold output oifname lo udp sport 20000-29999 drop",
            )
            block("iifname eth2 meta l4proto udp")
            server.succeed("systemctl stop connectivity-turn.service")
            retry(lambda _: status(beta)["turnServer"] == "backup", timeout_seconds=180)
            assert not json.loads(beta.succeed("cat /run/idr-connectivity/peers.json"))["peers"]
            server.succeed(f"{nft} delete table inet hold")
            wait_path("relay", ["TLS"], 180)
            assert all(status(m)["turnServer"] == "backup" for m in ends)
            assert download() == {"backup_TLS"}
            # The direct path's 90-second cooldown started before TURN
            # connected. Its expiry must not interrupt the TLS allocation.
            seconds = max(20, 100 - int(time.monotonic() - relayed_at))
            beta.succeed(f"ping -q -i 0.5 -c {2 * seconds + 1} fd10::1 | grep ' 0% packet loss'")
            wait_path("relay", ["TLS"], 1)

        with subtest("rendezvous alone cannot carry data when the relay is blocked too"):
            block("iifname eth2 tcp dport 5350")
            retry(lambda _: all(status(machine)["unavailable"] == 1 for machine in ends), timeout_seconds=45)
            for machine in ends:
                assert status(machine)["rendezvous"] == "connected"
            beta.fail("ping -c 1 -W 1 fd10::1")

        with subtest("the machines return to a direct path and release their relays"):
            for gateway in gateways:
                gateway.succeed("nft delete table inet outage")
            wait_path("punched", [None], 180)
            assert download() == {"direct"}

        with subtest("the path outlives the server"):
            server.succeed("systemctl stop backup.service backup-turn.service")
            # Longer than an unconfirmed path counts as available.
            beta.succeed("ping -q -i 0.5 -c 65 fd10::1 | grep ' 0% packet loss'")
            assert all(status(machine)["rendezvous"] != "connected" for machine in ends)
            wait_path("punched", [None], 1)
            assert download() == {"direct"}

        with subtest("no path had WireGuard's packets fragmented"):
            for machine in ends:
                machine.succeed("ip netns exec physical nstat -asz IpFragCreates | grep -E '^IpFragCreates +0 '")
      '';
    };
  };
}
