top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    guest = pkgs.pkgsLinux;
    serve = namespace: body: {
      idr.network.join = namespace;
      process.argv = [(lib.getExe guest.busybox) "httpd" "-f" "-p" "[::]:9080" "-h" (guest.writeTextDir "index.html" body)];
      systemd.service.serviceConfig.DynamicUser = true;
    };
    port = n: {
      proto = "tcp";
      port = n;
    };
    publicPort = n: port n // {sources = top.idr-lib.allNetworks;};
    published =
      lib.mapAttrs (_: address: {
        inherit address;
        sources =
          if lib.hasInfix ":" address
          then ["::/0"]
          else ["0.0.0.0/0"];
        interface = "external";
        proto = "tcp";
        port = 10080;
        targetPort = 9080;
      }) {
        web4 = "10.88.0.1";
        web6 = "2001:db8:88::1";
      };
    echo = lib.getExe guest.socat;
    udpProxy = {
      proto = "udp";
      host = "datagrams.test";
      port = 9055;
    };
    vrf = table: {
      netdevConfig = {
        Name = "testvrf";
        Kind = "vrf";
      };
      vrfConfig.Table = table;
    };
    udpRoute = port: {
      inherit port;
      proto = "udp";
      destinations = ["10.88.0.2"];
      interface = "external";
      masquerade = true;
    };
    resolvers = lib.genList (i: "192.0.2.${toString (i + 1)}") 16;
    invalid =
      (top.inputs.nixpkgs.lib.nixosSystem {
        inherit (guest.stdenv.hostPlatform) system;
        modules = [
          top.self.modules.nixos.network
          {
            system.stateVersion = "26.11";
            networking.enableIPv6 = false;
            idr.network.enable = true;
            system.services.worker = lib.mkMerge [
              (serve "missing" "invalid")
              {idr.network.links.disabled.inbound.http = port 9080;}
              {
                idr.network.links.root.routes = top.idr-lib.uplinkRoutes {
                  https = lib.mkIf true (port 443);
                  http = lib.mkIf false (port 80);
                };
              }
              {idr.network.links.root.routes.https.destinations = ["192.0.2.5"];}
            ];
            idr.network.providers.disabled.enabled = false;
            system.services.resolver = lib.mkMerge [
              (serve "merged" "resolver")
              {idr.network.dns.nameservers = lib.drop 8 resolvers;}
            ];
            idr.network.namespaces = let
              rule = {
                destinations = ["192.0.2.0/24"];
                proto = "tcp";
              };
            in {
              physical.networkd.networks.uplink.matchConfig.Name = "eth0";
              merged.dns.nameservers = lib.take 8 resolvers;
              merged.dns.zones."large.test".nameservers = resolvers;
              a = {
                dns.upstream = "b";
                links.b = {
                  routes.test =
                    rule
                    // {
                      port = {
                        from = 8000;
                        to = 8010;
                      };
                    };
                  publish.https = publicPort 8443;
                  proxies.wildcard = {
                    listen = "0.0.0.0:9080";
                    target = "127.0.0.1:9080";
                  };
                  proxies.specific = {
                    listen = "127.0.0.1:9080";
                    target = "127.0.0.1:9080";
                  };
                  proxies.both = {
                    host = "example.test";
                    port = 443;
                    listen = "127.0.0.1:443";
                  };
                };
                links.c.routes.test =
                  rule
                  // {
                    port = {
                      from = 8002;
                      to = 8012;
                    };
                  };
              };
              b.dns.zones."example.test".upstream = "a";
              c.links.root.publish.test = publicPort 1234;
              c.links.b.publish.https = publicPort 8443;
              c.links.disabled.routes = {private = {destinations = ["10.0.0.0/8"];};};
            };
          }
        ];
      }).config;
    errors = map (a: a.message) (lib.filter (a: !a.assertion) invalid.assertions);
    rejects = fragment: lib.assertMsg (lib.any (lib.hasInfix fragment) errors) "Expected a network error containing ${fragment}";
    acceptsPublication = fields: let
      receiver =
        (top.inputs.nixpkgs.lib.nixosSystem {
          inherit (guest.stdenv.hostPlatform) system;
          modules = [
            top.self.modules.nixos.network
            {idr.network.namespaces.receiver.links.root.publish.https = port 8443 // fields;}
          ];
        }).config.idr.network.namespaces.receiver;
    in
      (builtins.tryEval (builtins.deepSeq (top.idr-lib.enabledValues receiver.links.root.publish) true)).success;
  in {
    checks.network-links = assert let
      routes = invalid.system.services.worker.idr.network.links.root.routes;
    in
      lib.attrNames routes == ["https"] && routes.https.masquerade && routes.https.destinations == ["192.0.2.5"];
    assert lib.all rejects ["Two network proxies share" "networking.enableIPv6" "filterForward" "join of worker" "Required links of worker" "required link from c to disabled" "Routes of equal" "Published addresses" "systemd.network.netdevs on the machine" "DNS forwarding in b" "Each network proxy" "15 forwarders for . in merged, got 16" "15 forwarders for large.test in merged, got 16"];
    assert lib.assertMsg (acceptsPublication {sources = top.idr-lib.allNetworks;}
      && !lib.any acceptsPublication [
        {}
        {sources = [];}
        {sources = [(lib.mkIf false "192.0.2.1")];}
      ]) "A publication requires at least one source after evaluation.";
      pkgs.testers.runNixOSTest {
        name = "network-links";
        imports = with top.self.modules.nixosTest; [disk-storage kvm-clock];
        nodes.machine = {config, ...}: {
          imports = [top.self.modules.nixos.network];
          networking.nftables.enable = true;
          networking.firewall.filterForward = true;
          networking.firewall.allowedUDPPorts = [9055];
          networking.hosts."127.0.0.1" = ["datagrams.test"];
          networking.hosts."127.0.0.9" = lib.mkDefault ["moving.test"];
          networking.hosts."192.0.2.90" = ["inherited.test" "ASSETS.example.test" "peer.example.test"];
          networking.dhcpcd.denyInterfaces = ["probe0"];
          virtualisation.vlans = [1 2 3 4 5 6 7];
          boot.kernelModules = ["vrf"];
          environment.systemPackages = [guest.jq guest.socat guest.curl guest.nftables guest.dig guest.conntrack-tools];
          idr.network = {
            providers.disabled.enabled = false;
            namespaces = {
              disabled.networkd.netdevs."20-off".netdevConfig = {
                Name = "off";
                Kind = "dummy";
              };
              disabled.links.storage.publish = published;
              late.links.storage.publish.web = published.web4 // {port = 10083;};
              isolated.links.other.required = false;
              isolated.links.worker.required = true;
              isolated.networkd.netdevs."20-alone".netdevConfig = {
                Name = "alone";
                Kind = "dummy";
              };
              worker.links.disabled = {
                required = false;
                inbound.http = port 9080;
              };
              storage.links.worker = {
                required = false;
                names = ["proxy.test"];
                inbound = {
                  http = port 9080 // {localAddresses = ["127.0.0.1" "2001:db8:99::3" "10.89.0.1"];};
                  datagrams = {
                    proto = "udp";
                    port = 9060;
                    localAddresses = ["127.0.0.1"];
                  };
                };
              };
              worker.links.storage = {
                names = ["assets.example.test"];
                routes = {
                  dns = udpRoute 9053;
                  ntp = udpRoute 9123;
                  private.destinations = ["10.45.0.0/16"];
                  web = {
                    destinations = ["10.88.0.2" "2001:db8:88::2"];
                    interface = "external";
                    proto = "tcp";
                    port = 9080;
                    masquerade = true;
                  };
                };
                publish =
                  published
                  // {
                    stream = {
                      proto = "tcp";
                      address = "2001:db8:88::1";
                      sources = ["::/0"];
                      interface = "external";
                      port = 10081;
                      targetPort = 9056;
                    };
                    datagrams = {
                      proto = "udp";
                      address = "10.88.0.1";
                      sources = ["10.88.0.2"];
                      interface = "external";
                      port = 10082;
                      targetPort = 9055;
                    };
                  };
                proxies = {
                  v6 = {
                    listen = "[::1]:9998";
                    target = "[::1]:9080";
                  };
                  stream = {
                    listen = "/run/worker-storage.sock";
                    target = "127.0.0.1:9080";
                    listenGroup = "users";
                  };
                  udp = {
                    proto = "udp";
                    listen = "0.0.0.0:9053";
                    target = "127.0.0.1:9055";
                    idleSeconds = 2;
                  };
                  moving = {
                    proto = "udp";
                    listen = "127.0.0.1:9061";
                    target = "moving.test:9061";
                    idleSeconds = 5;
                    maxConnections = 2000;
                  };
                };
              };
              worker.links.other.routes = {
                https = {
                  destinations = ["10.45.0.0/16"];
                  proto = "tcp";
                  port = 443;
                };
                subnet = {
                  destinations = ["10.45.1.0/24"];
                  priority = 900;
                };
                high = {
                  destinations = ["10.45.0.0/16"];
                  proto = "tcp";
                  port = {
                    from = 65532;
                    to = 65535;
                  };
                };
              };
              other.networkd = {
                networks."20-virtual" = {
                  matchConfig.Name = "virtual";
                  address = ["10.90.0.1/24"];
                };
                netdevs."20-vrf" = vrf 501;
                netdevs."20-local".netdevConfig = {
                  Name = "scratch";
                  Kind = "dummy";
                };
                netdevs."20-replaced".netdevConfig = {
                  Name = "replaced";
                  Kind = "dummy";
                };
                netdevs."20-claimed".netdevConfig = {
                  Name = "claimed";
                  Kind = "dummy";
                };
                netdevs."20-changing".netdevConfig = {
                  Name = "changing";
                  Kind = "dummy";
                };
              };
              other.links.worker.firewall.input = "tcp dport 9080 accept";
              other.nftables.tables.audit.content = "chain in_audit { type filter hook input priority 10; counter; }";
              caller.dns.zones."link.idr".upstream = "worker";
              caller.firewall.uplinkInput = ''iifname "client" tcp dport 9080 accept'';
              root.links.storage.names = ["root-only.example.test"];
              caller.dns.upstream = "worker";
              caller.dns.zones."example.test".upstream = "worker";
              caller.links.worker.names = ["peer.example.test"];
              caller.links.storage.proxies.original = udpProxy;
              caller.links.worker.proxies.web = {
                host = "assets.example.test";
                port = 9080;
              };
            };
            interfaces.external = {
              namespace = "storage";
              kind = "macvlan";
              required = false;
              parent = "eth1";
              addresses = ["10.88.0.1/24" "2001:db8:88::1/64"];
            };
            interfaces.client = {
              namespace = "caller";
              kind = "macvlan";
              parent = "eth1";
              addresses = ["10.88.0.2/24" "2001:db8:88::2/64"];
            };
            interfaces.data = {
              namespace = "worker";
              match.macAddress = "52:54:00:12:02:01";
              addresses = ["10.89.0.1/24" "2001:db8:89::1/64"];
            };
            interfaces.late = {
              namespace = "late";
              match.macAddress = "02:00:00:aa:bb:01";
            };
            interfaces.left = {
              name = "swap";
              namespace = "worker";
              match.macAddress = "52:54:00:12:05:01";
            };
            interfaces.right = {
              name = "swap";
              namespace = "other";
              match.macAddress = "52:54:00:12:06:01";
            };
            interfaces.loan = {
              namespace = "worker";
              match.macAddress = "52:54:00:12:04:01";
            };
            interfaces.virtual = {
              namespace = "other";
              kind = "ipvlan";
              parent = "eth3";
            };
            interfaces.missing = {
              namespace = "worker";
              match.macAddress = "02:00:00:aa:bb:cc";
              required = false;
            };
          };
          system.services = {
            bind-address = {
              idr.network.placement = "root";
              idr.network.ipv6.address = "fd12:3456::91";
              process.argv = [echo "-T0.1" "-u" "OPEN:/dev/null" "UDP6-SENDTO:[::1]:9,bind=[fd12:3456::91]"];
              systemd.service.serviceConfig = {
                DynamicUser = true;
                Type = "oneshot";
                Restart = "no";
                RemainAfterExit = true;
              };
            };
            storage = lib.mkMerge [
              (serve "storage" "storage")
              {
                idr.network.links.worker.required = true;
                idr.network.interfaces.external = {};
                # Bind a second socket at startup to prove the address exists
                # before the application runs.
                systemd.service.serviceConfig.ExecStartPre = [
                  "${echo} -T0.1 -u OPEN:/dev/null UDP4-SENDTO:127.0.0.1:9,bind=10.88.0.1"
                  "${echo} -T0.1 -u OPEN:/dev/null UDP6-SENDTO:[::1]:9,bind=[2001:db8:88::1]"
                ];
              }
            ];
            other = serve "other" "other";
            worker = lib.mkMerge [
              (serve "worker" "worker")
              {idr.network.links.storage.ipv4.enable = true;}
            ];
            caller = serve "caller" "caller";
            mirror = {
              idr.network.join = "worker";
              imports = [
                {idr.network.links.root.publish.stream = publicPort 9056;}
                {
                  idr.network.links.root.publish.datagrams = {
                    proto = "udp";
                    sources = top.idr-lib.allNetworks;
                    port = 9055;
                  };
                }
              ];
              process.argv = [echo "UDP4-RECVFROM:9055,fork" "EXEC:${guest.coreutils}/bin/cat"];
              systemd.service.serviceConfig.DynamicUser = true;
            };
            echo = {
              idr.network.join = "storage";
              idr.network.links.worker.proxies.loop = {
                listenOnPeer = true;
                listen = "127.0.0.1:9999";
                target = "127.0.0.1:9080";
              };
              process.argv = [echo "UDP4-RECVFROM:9055,bind=127.0.0.1,fork" "EXEC:${guest.coreutils}/bin/cat"];
              systemd.service.serviceConfig.DynamicUser = true;
            };
          };
          environment.etc."test-network" = lib.mkIf config.idr.network.enable {
            text = builtins.toJSON {
              v4 = config.system.services.worker.idr.network.links.storage.ipv4.peerAddress;
              v6Only = config.idr.network.namespaces.caller.links.worker.ipv4.peerAddress;
              disabled = config.idr.network.namespaces.worker.links.disabled.ipv6.peerAddress;
              storage = config.system.services.worker.idr.network.links.storage.ipv6.peerAddress;
              inherit (config.idr.network) addresses;
            };
          };
          specialisation.disabled.configuration = {
            system.services = lib.mkForce {};
            idr.network = {
              enable = false;
              providers = lib.mkForce {};
              namespaces = lib.mkForce {};
              interfaces = lib.mkForce {};
            };
          };
          specialisation.renumber.configuration.idr.network.namespaces.worker.ipv4.address = "10.204.0.87";
          specialisation.incomplete.configuration = {
            idr.network.namespaces.worker.links.storage.publish = lib.mkForce {};
            idr.network.interfaces.missing.namespace = lib.mkForce "other";
            system.services.other.idr.network = {
              interfaces.missing.required = true;
              links.storage.publish = published;
            };
          };
          specialisation.udpOnly.configuration.networking.hosts = {
            "127.0.0.9" = [];
            "127.0.0.10" = ["moving.test"];
          };
          specialisation.udpOnly.configuration.idr.network.namespaces.worker.links.storage.proxies = {
            v6.listen = lib.mkForce "[::1]:9997";
            udp.listen = lib.mkForce "0.0.0.0:9054";
          };
          specialisation.udpOnly.configuration.system.services.mirror.idr.network.links.root.publish.stream.enable = false;
          specialisation.restricted.configuration = {
            networking.hosts."192.0.2.77" = ["new-root.test"];
            idr.network.namespaces.caller.firewall.uplinkInput = ''iifname "client" ip saddr 10.88.0.1 udp dport 9123 accept'';
            idr.network.namespaces.caller.links.storage.proxies.original.enable = false;
            idr.network.namespaces.caller.links.worker.proxies.moved = udpProxy;
            idr.network.namespaces.isolated.networkd.netdevs = lib.mkForce {};
            idr.network.namespaces.other.networkd.netdevs = lib.mkForce {
              "20-vrf" = vrf 502;
              "20-changing".netdevConfig = {
                Name = "changing";
                Kind = "bridge";
              };
            };
            idr.network.namespaces.worker.links.storage = {
              publish = {
                web6.enable = false;
                stream.enable = false;
                datagrams.enable = false;
              };
              routes.dns.masquerade = lib.mkForce false;
              routes.web.enable = false;
            };
            idr.network.interfaces.left.match.macAddress = lib.mkForce "52:54:00:12:06:01";
            idr.network.interfaces.right.match.macAddress = lib.mkForce "52:54:00:12:05:01";
            idr.network.interfaces.loan = lib.mkForce {
              namespace = "other";
              name = "claimed";
              kind = "macvlan";
              parent = "eth4";
            };
            idr.network.namespaces.caller.links.other.routes = {
              virtual = {
                destinations = ["fd12:1234::/64"];
                interface = "virtual";
              };
            };
            system.services.mirror.idr.network.links.root.publish = lib.mkForce {};
            system.services.echo.systemd.service.enable = false;
            idr.network.namespaces.storage.links.worker.inbound = {
              http.enable = false;
              datagrams.enable = false;
            };
            idr.network.namespaces.spare = {};
            system.services.spare = serve "spare" "spare";
            idr.network.namespaces.other.ipv6.address = "fd12:3456::87";
            idr.network.namespaces.worker.links.other.routes = {
              http = {
                destinations = ["10.45.0.0/16"];
                proto = "tcp";
                port = 80;
              };
            };
            idr.network.interfaces.data.name = "secondary";
            idr.network.interfaces.data.addresses = lib.mkForce ["10.89.0.2/24"];
            system.services.worker.idr.network.links.storage.inbound.http = port 9080;
            # The new unit starts before the commit that hands off ingress.
            system.services.request = {
              idr.network = {
                join = "other";
                links.worker.proxies = {
                  stream = {
                    listen = "127.0.0.1:9991";
                    target = "127.0.0.1:9080";
                  };
                  datagram = {
                    proto = "udp";
                    listen = "127.0.0.1:9992";
                    target = "127.0.0.1:9055";
                  };
                };
                links.storage.proxies.web = {
                  host = "proxy.test";
                  port = 9080;
                };
                links.storage.routes = {
                  web = {
                    proto = "tcp";
                    port = 9080;
                    destinations = ["10.88.0.2"];
                    masquerade = true;
                  };
                };
              };
              process.argv = [(lib.getExe guest.curl) "-fsS" "--max-time" "3" "http://10.88.0.2:9080/"];
              systemd.service.serviceConfig = {
                DynamicUser = true;
                Type = "oneshot";
                ExecStartPre = [
                  "${guest.python3}/bin/python3 ${guest.writeText "first-request.py" ''
                    import socket
                    from http.client import HTTPConnection

                    for host, port in [("127.0.0.1", 9991), ("proxy.test", 9080)]:
                        client = HTTPConnection(host, port, timeout=5)
                        client.request("GET", "/")
                        assert client.getresponse().read().strip() == b"worker"
                    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as client:
                        client.settimeout(5)
                        client.connect(("127.0.0.1", 9992))
                        client.send(b"probe")
                        assert client.recv(64) == b"probe"
                  ''}"
                ];
                Restart = "no";
                RemainAfterExit = true;
              };
            };
          };
        };
        testScript = ''
          import hashlib
          import json
          def inside(name, cmd):
              return "ip netns exec idr-" + name + " " + cmd
          def request(name, address, port=9080):
              host = f"[{address}]" if ":" in address else address
              return inside(name, f"curl --noproxy '*' -gfsS --max-time 2 http://{host}:{port}/")
          machine.start()
          machine.send_monitor_command("set_link vlan2 off")
          with subtest("services with a static IPv6 address start without carrier"):
              machine.wait_for_unit("worker.service")
              machine.succeed("ip -n idr-worker link show dev data | grep NO-CARRIER",
                              "ip -n idr-worker addr show dev data | grep 2001:db8:89::1")
              machine.send_monitor_command("set_link vlan2 on")
          with subtest("after a boot, a receiver without its interface holds back only its own publications"):
              machine.wait_for_unit("caller.service")
              assert machine.wait_until_succeeds(request("caller", "10.88.0.1", 10080), timeout=30).strip() == "worker"
              late_port = inside("storage", "nft list table inet idr_network_nat | grep 'dport 10083'")
              machine.succeed("idr-network status | jq -e '.observed.blocked == [\"late/late\"]'")
              machine.fail(late_port)
              # A receiver that is already open stays open through a failed pass.
              machine.succeed("ip -n idr-worker rule add pref 20000 to 192.0.2.88 lookup 43210")
              machine.wait_until_succeeds("idr-network status | jq -e '.observed.errors | has(\"worker/routes\")'", timeout=30)
              assert machine.succeed(request("caller", "10.88.0.1", 10080)).strip() == "worker"
              machine.succeed("ip -n idr-worker rule del pref 20000 to 192.0.2.88 lookup 43210",
                              "ip link set dev eth7 address 02:00:00:aa:bb:01")
              machine.wait_until_succeeds(late_port, timeout=30)
          machine.wait_for_unit("multi-user.target")
          machine.wait_for_unit("bind-address.service")
          machine.succeed("systemctl show bind-address -p After | grep -F idr-network-prepare.service",
                          "systemctl show bind-address -p ExecStartPre | grep -F 'idr-network wait bind-address'")
          for unit in ("storage", "worker", "other", "caller", "echo"):
              machine.wait_for_unit(unit + ".service")
          test_net = json.loads(machine.succeed("cat /etc/test-network"))
          addresses = test_net["addresses"]
          assert test_net["disabled"] is None
          machine.succeed("jq -e '.namespaces.isolated.links | has(\"worker\") and has(\"other\")' /etc/idr-network/config.json")
          assert test_net["storage"] == addresses["storage"]["ipv6"]
          assert test_net["v4"] == addresses["storage"]["ipv4"] and test_net["v4"]
          assert addresses["worker"]["ipv4"] and test_net["v6Only"] is None
          machine.succeed("idr-network status | jq -e '.observed.pending == [\"worker/missing\"] and .observed.blocked == []'")
          machine.wait_until_succeeds("ip -n idr-storage addr show dev external | grep 10.88.0.1", timeout=30)
          machine.wait_until_succeeds("ip -n idr-worker addr show dev data | grep 10.89.0.1", timeout=30)
          machine.fail("ip link show eth2")
          machine.wait_until_succeeds("ip -n idr-other addr show dev virtual | grep 10.90.0.1", timeout=30)
          machine.succeed("ip -n idr-other -d -j link show dev virtual | jq -e '.[0].linkinfo | .info_kind == \"ipvlan\" and .info_data.mode == \"l2\"'",
                          "ip -n idr-other link show scratch")
          machine.fail("ip link show scratch")
          machine.succeed("ip -n idr-isolated link show alone", "ip -n idr-other link show replaced")
          per_interface = machine.execute("test -e /proc/sys/net/ipv6/conf/all/force_forwarding")[0] == 0
          def check_devices(claimed, changing, ipv6):
              table, left, right = (501, 5, 6) if changing == "dummy" else (502, 6, 5)
              machine.wait_until_succeeds(f"ip -n idr-other -d -j link show testvrf | jq -e '.[0].linkinfo.info_data.table == {table}'", timeout=10)
              for ns, number in (("worker", left), ("other", right)):
                  machine.succeed(f"ip -n idr-{ns} link show swap | grep 52:54:00:12:0{number}:01")
              for name, kind in (("claimed", claimed), ("changing", changing)):
                  machine.succeed(f"ip -n idr-other -d -j link show {name} | jq -e '.[0].linkinfo.info_kind == \"{kind}\"'")
              settings = "net.ipv4.conf.virtual.forwarding " + (
                  "net.ipv6.conf.virtual.force_forwarding" if per_interface else "net.ipv6.conf.all.forwarding"
              )
              assert machine.succeed("ip netns exec idr-other sysctl -n " + settings).split() == ["1", ipv6]
          machine.succeed("ip -n idr-worker link show loan")
          machine.fail("ip link show eth4")
          check_devices("dummy", "dummy", "0")
          with subtest("a reverse grant requires routing on the peer"):
              machine.succeed("ip -n idr-worker rule add pref 20000 to 192.0.2.88 lookup 43210")
              machine.wait_until_succeeds("idr-network status | jq -e '.observed.errors[\"worker/routes\"] | contains(\"priority\")'", timeout=30)
              machine.fail("test -e /run/idr-network/ready/storage")
              machine.succeed("ip -n idr-worker rule del pref 20000 to 192.0.2.88 lookup 43210")
              machine.wait_until_succeeds("test -e /run/idr-network/ready/storage", timeout=30)
          direct = request("worker", addresses["storage"]["ipv6"])
          reverse = request("storage", addresses["worker"]["ipv4"])
          assert machine.succeed(direct).strip() == "storage"
          machine.succeed("ip -n idr-worker addr add 2001:db8:99::3/128 dev data nodad")
          aliases = [request("worker", addr) for addr in ("127.0.0.1", "2001:db8:99::3", "10.89.0.1")]
          for alias in aliases:
              assert machine.succeed(alias).strip() == "storage"
          machine.succeed("systemd-run --unit=alias-udp ip netns exec idr-storage ${echo} UDP4-RECVFROM:9060,fork EXEC:${guest.coreutils}/bin/cat")
          machine.wait_until_succeeds("ip netns exec idr-storage ss -lun | grep :9060")
          datagram = inside("worker", "socat -T2 - UDP4:127.0.0.1:9060,sourceport=19060,shut-none")
          assert machine.succeed("echo alias | " + datagram).strip() == "alias"
          alias_flow = inside("worker", "conntrack -L -p udp --dport 9060 --dst-nat") + " | grep 19060"
          machine.succeed(alias_flow, inside("worker", "conntrack -U -p udp --dport 9060 -t 600"))
          machine.fail(reverse)
          machine.succeed("ip -n idr-worker route add 10.0.0.0/8 dev data")
          with subtest("route and publish through a private namespace with a hardware uplink"):
              machine.succeed("grep -F root-only.example.test /etc/hosts")
              machine.fail("grep -F root-only.example.test /etc/idr-network/views/caller/hosts")
              machine.fail(request("caller", "10.88.0.1"))
              assert machine.succeed("echo reply | " + inside("caller", "socat -T2 - UDP4:10.88.0.1:10082,shut-none")).strip() == "reply"
              for host, server in [("10.88.0.2", "10.88.0.1"), ("2001:db8:88::2", "2001:db8:88::1")]:
                  assert machine.wait_until_succeeds(request("storage", host), timeout=15).strip() == "caller"
                  assert machine.succeed(request("worker", host)).strip() == "caller"
                  assert machine.succeed(request("caller", server, 10080)).strip() == "worker"
                  machine.fail(request("storage", server, 10080))
          assert machine.succeed(request("worker", addresses["other"]["ipv4"])).strip() == "other"
          assert machine.succeed(request("worker", "127.0.0.1", 9999)).strip() == "storage"
          assert machine.succeed("stat -c '%a %G' /run/worker-storage.sock").strip() == "660 users"
          assert machine.succeed("curl -sSf --unix-socket /run/worker-storage.sock http://localhost/").strip() == "storage"
          # A connected client drops replies from the default loopback address.
          # Avoid an empty datagram at EOF that keeps the echo server busy.
          # The first datagram activates the proxy. Keep listening after stdin
          # closes until the five-byte echo arrives or activation times out.
          def check_listeners(tcp, udp):
              assert machine.succeed(request("worker", "::1", tcp)).strip() == "storage"
              assert machine.succeed("echo test | " + inside("worker", f"socat -t5 -T5 - UDP4:127.0.0.2:{udp},shut-none,readbytes=5")).strip() == "test"
          check_listeners(9998, 9053)
          machine.fail(inside("caller", "ip -6 route get " + addresses["storage"]["ipv6"]))
          def lookup(unit,cmd):
              return f'nsenter --target "$(systemctl show {unit}.service --property=MainPID --value)" --mount --net -- ' + cmd
          resolve_storage = lookup("worker", "dig +short storage.link.idr AAAA | grep ^fd")
          machine.wait_until_succeeds(resolve_storage, timeout=30)
          machine.succeed(lookup("worker","dig +tcp +short assets.example.test A | grep ^10.203."))
          machine.wait_until_succeeds(lookup("caller","dig +short storage.link.idr A | grep ^10.203."),timeout=30)
          machine.succeed(lookup("caller", "dig +short assets.example.test A | grep ^127\\."))
          machine.succeed(lookup("caller", "dig +short peer.example.test AAAA | grep ^fd"))
          for host in ("assets.example.test", "peer.example.test"):
              result = machine.succeed(lookup("caller", f"getent hosts {host}"))
              assert "192.0.2.90" not in result, result
          machine.succeed(lookup("caller", "getent ahostsv4 inherited.test | grep -F 192.0.2.90"))
          assert {line.split()[0] for line in machine.succeed(lookup("caller", "getent ahostsv4 assets.example.test")).splitlines()} == {
              machine.succeed(lookup("caller", "dig +short assets.example.test A")).strip()
          }
          assert machine.succeed(lookup("caller","curl -sSf --noproxy '*' http://assets.example.test:9080/")).strip() == "storage"
          def route(dst, port):
              return json.loads(machine.succeed(inside("worker",f"ip -4 -j route get {dst} ipproto tcp dport {port}")))[0]["dev"]
          via_storage = route("10.45.2.1", 80)
          via_other = route("10.45.2.1", 443)
          assert route("10.46.2.1", 80) == "data" and "data" not in (via_storage, via_other)
          assert via_storage != via_other and route("10.45.1.1", 80) == via_other
          assert route("10.45.2.1", 65531) == via_storage
          assert route("10.45.2.1", 65532) == route("10.45.2.1", 65535) == via_other
          def invocation():
              return machine.succeed("systemctl show --property=InvocationID --value worker.service")
          previous = invocation()
          other = inside("other","nft ")
          with subtest("an unchanged commit and unrelated nft transactions need no network scan"):
              machine.wait_until_succeeds(
                  "idr-network commit 30 && idr-network status | jq -e '.observed.scanned == []' && "
                  "before=$(idr-network status | jq .observed.reconciliations) && "
                  + other + "add table inet foreign_owner && " + other + "delete table inet foreign_owner && "
                  "sleep 1 && test $(idr-network status | jq .observed.reconciliations) = $before", timeout=30)
          machine.succeed(other + "add table inet unrelated", other + "flush chain inet audit in_audit")
          machine.wait_until_succeeds(other + "list chain inet audit in_audit | grep counter", timeout=15)
          machine.wait_until_succeeds("idr-network status | jq -e '.observed | (.scanned | index(\"other\") != null) and (.scanned | length) < (.observed | length)'", timeout=15)
          machine.succeed(other + "list table inet unrelated")
          machine.succeed("idr-network metrics /run/network.prom",
                          "grep -E '^idr_network_phase_seconds_total.*phase=\"routing\"' /run/network.prom | awk '{exit !($2 > 0)}'",
                          "grep -E '^idr_network_notifications_total.*kind=\"OtherTable\".* [1-9]' /run/network.prom",
                          "grep -E '^idr_network_scans_total.*scope=\"partial\".* [1-9]' /run/network.prom",
                          "grep -E '^idr_network_last_wait_success.*action=\"commit\".* 1$' /run/network.prom",
                          "grep -E '^idr_network_bytes_total.*namespace=\"worker\".* [1-9]' /run/network.prom",
                          "grep -E '^idr_network_proxy_active.*worker/udp/.* 1$' /run/network.prom")
          with subtest("commit succeeds before the collector starts and its trace reaches the collector later"):
              network = "IDR_NETWORK_OTLP_HTTP=http://127.0.0.1:4318/v1/traces idr-network "
              machine.succeed(network + "commit 30", network + "metrics /run/network.prom")
              machine.succeed("systemd-run --unit=collector ${guest.python3}/bin/python3 ${guest.writeText "collector.py" ''
            from http.server import BaseHTTPRequestHandler, HTTPServer
            from pathlib import Path
            class Handler(BaseHTTPRequestHandler):
                def do_POST(self):
                    assert self.path == "/v1/traces"
                    Path("/run/traces.json").write_bytes(self.rfile.read(int(self.headers["Content-Length"])))
                    self.send_response(200)
                    self.end_headers()
            HTTPServer(("127.0.0.1", 4318), Handler).handle_request()
          ''}")
              machine.wait_until_succeeds("ss -ltn | grep 127.0.0.1:4318")
              machine.succeed(network + "metrics /run/network.prom",
                              "jq -e '.resourceSpans[].scopeSpans[].spans[] | select(.name == \"network.commit\")' /run/traces.json")
          # Another manager may use the same route protocol number.
          machine.succeed(
              "ip -n idr-worker addr add 192.0.2.55/32 dev idr-local",
              "ip -n idr-worker route add 192.0.2.67 dev data src 10.89.0.1 proto 178",
              "ip -n idr-worker rule add pref 23000 to 192.0.2.88 lookup 43210 protocol 178",
          )
          pinned = machine.succeed("stat -Lc %i /run/netns/idr-other")
          machine.succeed("systemctl stop idr-networkd.service", "ip netns del idr-other")
          with subtest("recover an interrupted macvlan creation"):
              alias = json.loads(machine.succeed("ip -n idr-caller -j link show client"))[0]["ifalias"]
              temporary = "idrv" + hashlib.sha256(alias.encode()).hexdigest()[:11]
              machine.succeed("ip -n idr-caller link del client",
                              f"ip link add link eth1 name {temporary} type macvlan mode bridge")
          machine.succeed(direct)
          peer = addresses["storage"]["ipv6"]
          nic = json.loads(machine.succeed(f"ip -n idr-worker -6 -j route get {peer}"))[0]["dev"]
          neighbour = f"ip -n idr-worker -6 -j neigh show to {peer} dev {nic}"
          mac = json.loads(machine.succeed(neighbour))[0]["lladdr"]
          machine.succeed(f"ip -n idr-worker -6 neigh replace {peer} lladdr 02:00:00:00:00:aa nud permanent dev {nic}",
                          f"ip -n idr-worker -6 route del {peer}/128 dev {nic}")
          assert json.loads(machine.succeed(neighbour))[0]["lladdr"] != mac
          machine.fail(direct)
          machine.succeed(inside("worker", "ip link del dev " + via_other))
          machine.fail(inside("worker","ip route get 10.45.2.1 ipproto tcp dport 443"))
          machine.succeed("systemctl start idr-networkd.service")
          assert json.loads(machine.succeed(neighbour))[0]["lladdr"] == mac
          assert machine.succeed(direct).strip() == "storage"
          machine.succeed("ip -n idr-caller link show client")
          machine.fail(f"ip link show {temporary}")
          # The replacement macvlan has a new MAC at the same IP.
          machine.succeed("ip -n idr-storage neigh flush dev external")
          assert machine.succeed("stat -Lc %i /run/netns/idr-other") == pinned
          machine.succeed("ip -n idr-other link delete replaced", "ip -n idr-other link add replaced type dummy")
          replacement = machine.succeed("ip -n idr-other -o link show replaced")
          machine.succeed(
              "ip -n idr-worker addr show dev idr-local | grep -F '192.0.2.55/32'",
              "ip -n idr-worker route show proto 178 | grep -F '192.0.2.67 dev data'",
              "ip -n idr-worker rule show | grep -F 'lookup 43210'",
          )
          assert machine.succeed(request("worker", addresses["other"]["ipv4"])).strip() == "other"
          assert route("10.45.2.1", 443) == via_other
          machine.succeed(inside("worker", "ip link del dev " + via_storage))
          machine.wait_until_succeeds(direct, timeout=15)
          machine.succeed(
              "ip netns add sender",
              "ip link add probe0 type veth peer name probe1 netns sender",
              "ip addr add 198.18.0.1/30 dev probe0",
              "ip link set probe0 up",
              "ip -n sender addr add 198.18.0.2/30 dev probe1",
              "ip -n sender link set probe1 up",
          )
          with subtest("root and private IPv6 publications drain before forwarding stops"):
              machine.succeed("systemd-run --unit=server ip netns exec idr-worker ${echo} TCP6-LISTEN:9056,ipv6only=0,reuseaddr,fork EXEC:${guest.coreutils}/bin/cat")
              machine.wait_until_succeeds("ip netns exec idr-worker ss -lnt | grep :9056", timeout=15)
              client = "${guest.python3}/bin/python3 ${guest.writeText "stream.py" ''
            import socket
            import sys
            import time
            from pathlib import Path

            host, port, marker = sys.argv[1:]
            with socket.create_connection((host, int(port)), timeout=5) as stream:
                while True:
                    stream.sendall(b"x")
                    assert stream.recv(1) == b"x"
                    Path(marker).touch()
                    time.sleep(0.1)
          ''}"
              machine.succeed(f"systemd-run --unit=stream ip netns exec sender {client} 198.18.0.1 9056 /run/stream-ready",
                              f"systemd-run --unit=stream6 ip netns exec idr-caller {client} 2001:db8:88::1 10081 /run/stream6-ready")
              streams = "test -e /run/stream-ready && test -e /run/stream6-ready"
              machine.wait_until_succeeds(streams, timeout=15)
              machine.fail("/run/booted-system/specialisation/renumber/bin/switch-to-configuration test >/run/renumber.log 2>&1", timeout=20)
              machine.succeed("grep -F 'Cannot replace published address' /run/renumber.log", direct)
              assert machine.succeed(request("caller", "10.88.0.1", 10080)).strip() == "worker"
              # Only the new address of the target answers.
              machine.succeed("systemd-run --unit=silent " + inside("storage", "${echo} -u UDP4-RECV:9061,bind=127.0.0.9 OPEN:/dev/null"),
                              "systemd-run --unit=answering " + inside("storage", "${guest.python3}/bin/python3 ${guest.writeText "answering.py" ''
            import socket

            with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as server:
                server.bind(("127.0.0.10", 9061))
                while True:
                    data, client = server.recvfrom(64)
                    server.sendto(data, client)
          ''}"),
                              "systemd-run --unit=clients -p LimitNOFILE=4096 " + inside("worker", "${guest.python3}/bin/python3 ${guest.writeText "clients.py" ''
            import socket
            import time
            from pathlib import Path

            waiting = {socket.socket(socket.AF_INET, socket.SOCK_DGRAM) for _ in range(1100)}
            for client in waiting:
                client.connect(("127.0.0.1", 9061))
                client.setblocking(False)
            while waiting:
                for client in waiting:
                    client.send(b"x")
                    time.sleep(0.001)
                for client in list(waiting):
                    try:
                        client.recv(64)
                        waiting.remove(client)
                    except BlockingIOError:
                        pass
            Path("/run/all-answered").touch()
          ''}"))
              machine.wait_until_succeeds("idr-network metrics /run/network.prom && grep -E '^idr_network_proxy_sessions.*worker/udp/127.0.0.1:9061.* 1100$' /run/network.prom", timeout=30)
              moving = machine.succeed("jq -r '.proxies | to_entries[] | select(.value == \"worker/udp/127.0.0.1:9061\").key' /etc/idr-network/config.json").strip()
              moving_id = f"systemctl show -P InvocationID {moving}.service"
              moving_before = machine.succeed(moving_id)
              machine.succeed("/run/booted-system/specialisation/udpOnly/bin/switch-to-configuration test",
                              "idr-network status | jq -e '.observed.draining > 0'")
              with subtest("disabling one imported publication preserves the other"):
                  machine.fail("echo new | ip netns exec sender socat -T2 - TCP4:198.18.0.1:9056,connect-timeout=2 | grep -Fx new")
                  assert machine.succeed("echo udp | ip netns exec sender socat -T2 - UDP4:198.18.0.1:9055,shut-none,readbytes=4").strip() == "udp"
              check_listeners(9997, 9054)
              with subtest("clients that keep sending follow a silent target to its new address"):
                  machine.wait_until_succeeds("test -e /run/all-answered", timeout=30)
                  assert machine.succeed(moving_id) == moving_before
                  machine.succeed("systemctl stop silent answering")
              caller_pid = machine.succeed("systemctl show caller -p MainPID --value")
              lookup_proxy = lookup("caller", "getent ahostsv4 datagrams.test")
              proxy = machine.succeed(lookup_proxy).split()[0]
              assert proxy.startswith("127.") and proxy != "127.0.0.1"
              machine.succeed(f"systemd-run --unit=udp-test ip netns exec idr-caller ${guest.python3}/bin/python3 ${guest.writeText "udp.py" ''
            import socket
            import sys
            import time
            from pathlib import Path

            with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as client:
                client.settimeout(8)
                client.connect((sys.argv[1], 9055))
                client.send(b"before")
                assert client.recv(64) == b"before"
                Path("/run/udp-ready").touch()
                while not Path("/run/udp-moved").exists():
                    time.sleep(0.1)
                client.send(b"after")
                assert client.recv(64) == b"after"
                Path("/run/udp-ok").touch()
          ''} {proxy}")
              machine.wait_until_succeeds("test -e /run/udp-ready", timeout=12)
              def nat_flow(port):
                  return inside("storage", f"conntrack -L -p udp --orig-dst 10.88.0.2 --dport {port} --src-nat") + " | grep -F 'dst=10.88.0.1 '"
              for port in (9053, 9123):
                  machine.succeed("echo probe | " + inside("worker", f"socat -u - UDP4-SENDTO:10.88.0.2:{port}"))
                  machine.succeed(nat_flow(port))
                  machine.succeed(inside("storage", f"conntrack -U -p udp --orig-dst 10.88.0.2 --dport {port} -t 180"))
              # The client sends first to public port 10082, translated to 9055.
              incoming = inside("caller", "socat -T2 - UDP4:10.88.0.1:10082,sourceport=9123,shut-none,readbytes=5")
              assert machine.succeed("echo call | " + incoming).strip() == "call"
              machine.succeed(inside("worker", "conntrack -U -p udp --orig-src 10.88.0.2 --sport 9123 --dport 9055 -t 180"))
              machine.succeed("/run/booted-system/specialisation/restricted/bin/switch-to-configuration test")
              machine.fail(nat_flow(9053))
              machine.succeed(nat_flow(9123))
              machine.succeed("touch /run/udp-moved")
              machine.wait_until_succeeds("test -e /run/udp-ok", timeout=12)
              with subtest("a withdrawn UDP listener can still receive replies on an allowed route"):
                  machine.fail("echo call | " + incoming + " | grep -Fx call")
                  machine.succeed("systemctl stop mirror",
                                  "systemd-run --unit=peer ip netns exec idr-caller ${echo} UDP4-RECVFROM:9123 EXEC:${guest.coreutils}/bin/cat")
                  machine.wait_until_succeeds(inside("caller", "ss -lun | grep :9123"))
                  outgoing = inside("worker", "socat -T2 - UDP4:10.88.0.2:9123,sourceport=9055,shut-none,readbytes=5")
                  assert machine.succeed("echo back | " + outgoing).strip() == "back"
                  machine.succeed("systemctl start mirror")
              assert machine.succeed("systemctl show caller -p MainPID --value") == caller_pid
              machine.succeed("grep -F new-root.test /etc/hosts", lookup("caller", "grep -F new-root.test /etc/hosts"))
              assert machine.succeed(lookup_proxy).split()[0] == proxy
              machine.fail(lookup("worker", "grep -F new-root.test /etc/hosts"))
              machine.succeed("rm /run/stream-ready /run/stream6-ready")
              machine.wait_until_succeeds(streams, timeout=10)
              assert machine.succeed(request("caller", "10.88.0.1", 10080)).strip() == "worker"
              v6 = "external.force_forwarding" if per_interface else "all.forwarding"
              setting = f"ip netns exec idr-storage sysctl -n net.ipv6.conf.{v6}"
              assert machine.succeed(setting).strip() == "1"
              machine.succeed("systemctl stop stream stream6 server")
              machine.wait_until_succeeds(setting + " | grep -Fx 0", timeout=30)
              machine.wait_until_succeeds("sysctl -n net.ipv4.ip_forward | grep -Fx 0", timeout=30)
          machine.succeed("systemctl is-active request.service", "ip -n idr-worker addr show dev secondary | grep 10.89.0.2")
          machine.fail("ip -n idr-other link show scratch", "ip -n idr-isolated link show alone")
          machine.succeed("ip link show eth4")
          machine.fail("ip -n idr-worker link show loan")
          check_devices("macvlan", "bridge", "1")
          machine.succeed("ip -n idr-isolated link show idr-local")
          assert machine.succeed("ip -n idr-other -o link show replaced") == replacement
          wants = machine.succeed("systemctl show request -p Wants --value").split()
          assert len([u for u in wants if u.startswith("idr-network-proxy-") and u.endswith(".socket")]) == 3, wants
          machine.succeed("systemctl show request -p NRestarts | grep -Fx NRestarts=0")
          machine.fail(request("worker", "127.0.0.1", 9999))
          assert route("10.45.2.1", 80) == via_other
          machine.fail("ip -n idr-worker link show data")
          def local_ips():
              output = machine.succeed("ip -n idr-other -j -6 addr show dev idr-local")
              return {a["local"] for a in json.loads(output)[0]["addr_info"]}
          assert local_ips() == {"fd12:3456::87"}
          assert machine.succeed(request("worker", "fd12:3456::87")).strip() == "other"
          machine.fail("ip -n idr-worker addr show dev secondary | grep 10.89.0.1")
          machine.fail(direct)
          assert machine.succeed(aliases[0]).strip() == "worker"
          machine.fail(alias_flow)
          machine.succeed("systemctl stop alias-udp")
          assert machine.succeed(reverse).strip() == "worker"
          assert invocation() == previous
          with subtest("retirement waits for the last consumer in another UID"):
              machine.succeed(
                  "systemctl is-active idr-network-resolv@spare.service",
                  "systemd-run --unit=holder -p DynamicUser=yes -p NetworkNamespacePath=/run/netns/idr-spare ${guest.coreutils}/bin/sleep infinity",
                  "systemd-run --unit=restore --remain-after-exit --no-block -p Type=oneshot /run/booted-system/bin/switch-to-configuration test",
              )
              machine.wait_until_succeeds("idr-network status | jq -e '.observed.errors[] | contains(\"Waiting for clients of spare\")'", timeout=30)
              machine.succeed("ip -n idr-spare link show idr-local", "systemctl stop holder.service")
              machine.wait_for_unit("restore.service")
              check_listeners(9998, 9053)
              machine.fail("test -e /run/netns/idr-spare", "systemctl is-active idr-network-resolv@spare.service")
              machine.succeed("systemctl start idr-network-resolv@spare.service", resolve_storage)
          machine.succeed("ip -n idr-worker addr show dev data | grep 10.89.0.1")
          machine.wait_until_succeeds("ip -n idr-other link show scratch && ip -n idr-isolated link show alone", timeout=15)
          machine.succeed("ip -n idr-worker link show loan")
          machine.fail("ip link show eth4")
          check_devices("dummy", "dummy", "0")
          machine.fail(lookup("caller", "grep -F new-root.test /etc/hosts"))
          assert machine.succeed(lookup_proxy).split()[0] == proxy
          assert "fd12:3456::87" not in local_ips()
          assert route("10.45.2.1", 80) == via_storage
          machine.succeed(direct)
          machine.fail(reverse)
          machine.succeed("idr-network status | jq -e '.observed.errors == {} and .observed.committed'")
          with subtest("a required interface blocks the switch but preserves running workloads"):
              machine.fail("/run/booted-system/specialisation/incomplete/bin/switch-to-configuration test", timeout=150)
              machine.succeed(
                  "systemctl is-failed idr-network-commit.service",
                  "idr-network status | jq -e '.observed.blocked | index(\"other\") != null'",
                  "test -e /run/idr-network/ready/storage",
                  "idr-network metrics /run/network.prom",
                  "grep -Fxq 'idr_network_converged 0' /run/network.prom",
                  "grep -E '^idr_network_last_wait_success.*action=\"commit\".* 0$' /run/network.prom",
                  direct,
              )
              machine.fail("test -e /run/idr-network/ready/other")
              assert machine.succeed(request("caller", "10.88.0.1", 10080)).strip() == "worker"
              assert invocation() == previous
              machine.succeed("/run/booted-system/bin/switch-to-configuration test")
              machine.succeed("test -e /run/idr-network/ready/other", direct)
              assert invocation() == previous
          with subtest("disabling network management releases the namespaces and NIC"):
              probe = "ip netns exec sender socat -T2 - UDP4:198.18.0.1:9055,sourceport=19055"
              assert machine.succeed("echo worker | " + probe).strip() == "worker"
              machine.succeed("systemctl stop idr-networkd.service",
                              "ip -n idr-caller link del client",
                              f"ip link add link eth1 name {temporary} type macvlan mode bridge",
                              "/run/booted-system/specialisation/disabled/bin/switch-to-configuration test")
              machine.fail(f"ip link show {temporary}")
              machine.succeed("systemd-run --unit=local-mirror ${echo} UDP4-RECVFROM:9055,fork EXEC:${guest.coreutils}/bin/cat")
              machine.wait_until_succeeds("ss -uln | grep :9055")
              assert machine.succeed("echo root | " + probe).strip() == "root"
              machine.succeed("ip link show eth2")
              root_v6 = "force_forwarding" if per_interface else "forwarding"
              assert machine.succeed(f"sysctl -n net.ipv4.ip_forward net.ipv6.conf.all.{root_v6}").split() == ["0", "0"]
              machine.fail("ip link show idr-local", "test -e /run/idr-network/root", "nft list table inet idr_network")
              for name in ("storage", "worker", "caller", "other", "@dns"):
                  machine.fail(f"test -L /run/netns/idr-{name}")
        '';
      };
  };
}
