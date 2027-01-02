top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.mesh-physical = pkgs.testers.runNixOSTest ({
      meshFixture,
      nodes,
      ...
    }: let
      time = import ../../time/checks/physical.nix {inherit top lib pkgs meshFixture nodes;};
      sshSources = ["192.168.1.0/29" "2001:db8:1::1"];
    in {
      imports = [(lib.modules.importApply ./fixture.nix {inherit top;}) time.fixture];
      name = "mesh-physical";
      nodes.alpha = {
        environment.systemPackages = [pkgs.netcat];
        networking.interfaces.eth1.ipv6.addresses = [
          {
            address = "2001:db8:1::1";
            prefixLength = 64;
          }
        ];
        services.dnsmasq = {
          enable = true;
          settings = {
            interface = "eth1";
            bind-interfaces = true;
            address = "/physical.test/192.168.1.1";
            log-queries = true;
          };
        };
        # Answer for every DNS server on the internet, to count all queries.
        networking.nftables.tables.internet = {
          family = "ip";
          content = ''
            chain prerouting {
              type nat hook prerouting priority dstnat; policy accept;
              iifname "eth1" meta l4proto { tcp, udp } th dport 53 redirect
            }
          '';
        };
        networking.firewall.allowedTCPPorts = [53];
        networking.firewall.allowedUDPPorts = [53 60006 60007];
      };
      nodes.beta = {
        networking.interfaces.eth1.ipv6.addresses = [
          {
            address = "2001:db8:1::2";
            prefixLength = 64;
          }
        ];
        # Apply the fallback after the etcd proxy's own network file.
        systemd.network.networks."zz-catch-all" = {
          matchConfig.Name = "idr-*";
          address = ["192.0.2.87/32"];
        };
        # Only the uplink manager learns this DNS address.
        systemd.network.netdevs.test-bridge.netdevConfig = {
          Kind = "bridge";
          Name = "uplink0";
        };
        systemd.network.netdevs.test-tun.netdevConfig = {
          Kind = "tun";
          Name = "tunnel0";
        };
        idr.network.physical.netdevs.test-tun = "uplink";
        systemd.network.networks."05-test-member" = {
          matchConfig.Name = "eth1";
          bridge = ["uplink0"];
        };
        systemd.network.networks."05-test-bridge" = {
          matchConfig.Name = "uplink0";
          address = ["192.168.1.2/24" "2001:db8:1::2/64"];
          gateway = ["192.168.1.1"];
          dns = ["192.168.1.1"];
          routes = [
            {
              Destination = "198.51.100.0/24";
              Gateway = "192.168.1.1";
            }
            {
              Destination = "203.0.113.0/24";
              Gateway = "192.168.1.1";
            }
          ];
        };
        boot.initrd = {
          systemd.network.enable = true;
          availableKernelModules = ["virtio_net"];
          systemd.network.netdevs.test-bridge.netdevConfig = {
            Kind = "bridge";
            Name = "uplink0";
          };
          systemd.network.networks."10-member" = {
            matchConfig.Name = "eth1";
            bridge = ["uplink0"];
          };
          systemd.network.networks."10-uplink" = {
            matchConfig.Name = "uplink0";
            address = ["192.168.1.2/24"];
          };
          systemd.services.check-initrd-uplink = {
            wantedBy = ["initrd.target"];
            before = ["initrd.target" "initrd-switch-root.target"];
            after = ["systemd-networkd.service"];
            unitConfig.DefaultDependencies = false;
            serviceConfig = {
              Type = "oneshot";
              ExecStart = [
                "${pkgs.systemd}/lib/systemd/systemd-networkd-wait-online -i uplink0:routable --timeout=60"
                "${pkgs.coreutils}/bin/test ! -e /run/netns/physical"
                "${pkgs.coreutils}/bin/touch /run/initrd-uplink-ready"
              ];
            };
          };
        };
        idr.network.physical.enable = true;
        networking.firewall.filterForward = true;
        imports = [top.self.modules.nixos.qemu-host];
        idr.qemu-host.enable = true;
        idr.network.physical.extraForwardRules = ''
          iifname "hotspot" oifname "uplink0" ip saddr 198.18.1.2 ip protocol icmp accept
          iifname "uplink0" oifname "hotspot" ct state established,related accept
        '';
        idr.network.namespaces.physical.nftables.tables.hotspot.content = ''
          chain translate {
            type nat hook postrouting priority srcnat; policy accept;
            iifname "hotspot" oifname "uplink0" ip saddr 198.18.1.2 masquerade
          }
        '';
        services.openssh.enable = true;
        # Start with a physical listener, then migrate to the routed daemon.
        services.openssh.listenAddresses = [{addr = "192.168.1.2";} {addr = "[2001:db8:1::2]";}];
        networking.hosts."127.0.0.1" = ["root-http.test"];
        idr.network.namespaces.physical.links.root.proxies.web = {
          host = "root-http.test";
          port = 8084;
        };
        system.services.probe = {
          idr.network = lib.mkDefault {join = "app";};
          process.argv = ["${pkgs.coreutils}/bin/sleep" "infinity"];
          systemd.service.serviceConfig.DynamicUser = true;
        };
        system.services.app.idr.network.links.physical.publish.web = {
          proto = "tcp";
          port = {
            from = 8080;
            to = 8081;
          };
          sources = ["192.168.1.1/32" "2001:db8:1::1/128"];
        };
        specialisation.ingressOnly.configuration = {
          # A route that networkd made before its restart leaves with a reload.
          systemd.network.networks."05-test-bridge".routes = lib.mkForce [];
          idr.network.physical.ssh.sources = sshSources;
          idr.network.namespaces.root.links.physical = {
            publish = {
              web = {
                proto = "tcp";
                sources = top.idr-lib.allNetworks;
                port = 8084;
              };
              datagrams = {
                proto = "udp";
                sources = top.idr-lib.allNetworks;
                port = 8085;
              };
            };
          };
          system.services.app.idr.network.links.physical.publish = {
            extra = {
              proto = "tcp";
              sources = top.idr-lib.allNetworks;
              port = 8083;
            };
            datagrams = {
              proto = "udp";
              sources = top.idr-lib.allNetworks;
              port = 8086;
            };
          };
        };
        specialisation.drainLast.configuration = {
          system.services.probe.idr.network.placement = "root";
          system.services.app.idr.network.links.physical.publish.web.enable = false;
          idr.network.namespaces.root.links.physical = {
            # A way to every DNS server, without an upstream.
            routes = top.idr-lib.uplinkRoutes {internet = {};};
            publish = {
              web = {
                proto = "tcp";
                sources = top.idr-lib.allNetworks;
                port = 8080;
              };
              datagrams = {
                proto = "udp";
                sources = top.idr-lib.allNetworks;
                port = 8086;
              };
            };
          };
        };
        specialisation.migration.configuration = {
          # A route that leaves the configuration with the change that restarts networkd.
          systemd.network.networks."05-test-bridge".routes = lib.mkForce [
            {
              Destination = "203.0.113.0/24";
              Gateway = "192.168.1.1";
            }
          ];
          services.openssh.listenAddresses = lib.mkForce [];
          idr.network.physical.ssh.sources = sshSources;
          system.services.probe.idr.network.placement = "physical";
          networking.search = ["corp.example"];
          networking.hosts."127.0.0.1" = ["second-http.test"];
          idr.network.namespaces.physical.links.root.proxies.second = {
            host = "second-http.test";
            port = 8084;
          };
          systemd.network.networks."90-unused".matchConfig.Name = "unused";
          idr.network.namespaces.root.dns.upstream = "physical";
          idr.network.namespaces.physical.dns.zones."split.physical.test".nameservers = ["192.168.1.1"];
          idr.network.namespaces.root.mainTablePrefixes = ["198.18.0.0/24"];
          idr.network.namespaces.root.links.physical.natSources.guests.sources = ["198.18.0.2"];
          idr.network.namespaces.root.links.physical = {
            routes = {
              internet = {
                destinations = ["0.0.0.0/0" "::/0"];
                masquerade = true;
              };
            };
            publish = {
              web = {
                proto = "tcp";
                port = 8083;
                sources = ["192.168.1.1/32" "2001:db8:1::1/128"];
              };
              datagrams = {
                proto = "udp";
                sources = top.idr-lib.allNetworks;
                port = {
                  from = 8085;
                  to = 8086;
                };
              };
            };
          };
          system.services.app.idr.network.dns.upstream = "physical";
          system.services.app.idr.network.links.physical = {
            publish.extra = {
              proto = "tcp";
              sources = top.idr-lib.allNetworks;
              port = 8082;
            };
            routes = {
              etcd = {
                masquerade = true;
                destinations = ["0.0.0.0/0" "::/0"];
                proto = "tcp";
                port = 2379;
              };
              media = {
                proto = "udp";
                port = {
                  from = 60006;
                  to = 60008;
                };
                destinations = ["192.168.1.1"];
                masquerade = true;
              };
            };
          };
        };
        systemd.services.root-keepalive = {
          wantedBy = ["multi-user.target"];
          serviceConfig.ExecStart = "${pkgs.python3}/bin/python3 -m http.server 8083 --bind :: --protocol HTTP/1.1 --directory ${pkgs.writeTextDir "index.html" "root"}";
        };
        systemd.services.root-http = {
          wantedBy = ["multi-user.target"];
          serviceConfig.ExecStart = "${lib.getExe pkgs.busybox} httpd -f -p [::]:8084 -h ${pkgs.writeTextDir "index.html" "root"}";
        };
      };
      testScript =
        meshFixture.script
        + ''
          import re

          setup_mesh()
          ${time.start}

          def check_probe(namespace):
              beta.wait_for_unit("probe.service")
              beta.succeed(f'test /proc/$(systemctl show -p MainPID --value probe)/ns/net -ef {namespace}')

          check_probe("/run/idr-mesh-netns/app/namespace")
          beta.wait_until_succeeds("ip -n physical tuntap show | grep '^tunnel0: tun'", timeout=30)
          manager = beta.succeed("systemctl show -P MainPID idr-networkd").strip()
          beta.succeed(f"test /proc/{manager}/ns/mnt -ef /proc/1/ns/mnt")
          for unit in ("idr-physical-networkd", "idr-physical-resolved"):
              pid = beta.succeed(f"systemctl show -p MainPID --value {unit}").strip()
              beta.succeed(f"grep -Eq '^NoNewPrivs:[[:space:]]+1$' /proc/{pid}/status")
          beta.succeed("test -e /run/initrd-uplink-ready", "ip -n physical addr show uplink0 | grep 192.168.1.2")
          assert beta.succeed("stat -c '%a:%U' /run/idr-physical").strip() == "700:root"
          beta.fail("ip link show eth1", "ip -4 route get 1.1.1.1", "ip -6 route get 2606:4700:4700::1111")
          beta.succeed(etcd + f"--user=root:public-test-root get {scope} --prefix --limit=1 -w json | jq -e '.count > 0'")
          with subtest("isolated helpers answer on their inherited sockets and reach their peers"):
              health = ${toString nodes.beta.idr.mesh.portRange.from}
              alpha.wait_until_succeeds(f"printf idr-mesh-health-v1 | ${pkgs.socat}/bin/socat -T2 - UDP4:192.168.1.2:{health} | grep -Fx idr-mesh-health-v1", timeout=30)
              for unit in ("idr-mesh-health", "idr-mesh-agent", "idr-etcd-local-main"):
                  pid = beta.succeed(f"systemctl show -P MainPID {unit}").strip()
                  beta.succeed(f"test ! /proc/{pid}/ns/user -ef /proc/1/ns/user",
                               f"grep -Eq '^CapBnd:[[:space:]]+0+$' /proc/{pid}/status")
          beta.succeed("ip -n idr-mesh-app link show idr-mesh")
          alpha.wait_until_succeeds(request("beta"))
          beta.wait_until_succeeds(request("alpha"))

          def queries(name=""):
              log = alpha.succeed("journalctl -u dnsmasq -o cat --no-pager")
              return [line for line in log.splitlines()
                      if re.search(rf"query\[\w+\] \S*{re.escape(name)} from (192\.168\.1\.2|2001:db8:1::2)$", line)]

          def lookup(name, service=None):
              command = f"getent ahosts {name}"
              return inside(command, service) if service else command

          with subtest("without a declared upstream, only local names resolve and no query leaves the machine"):
              beta.succeed(lookup("beta"), lookup("root-http.test"), lookup("main.etcd.internal"),
                           lookup("app.link.idr", "idr-etcd-proxy-main"), lookup("root-http.test", "idr-etcd-proxy-main"),
                           lookup("physical.link.idr", "app"), lookup(f"{instances['alpha']['id']}.mesh", "app"))
              for service in (None, "app", "probe"):
                  beta.fail(lookup("undeclared.physical.test", service))
              assert queries() == [], queries()
              for service in (None, "idr-physical-resolved"):
                  command = "resolvectl status"
                  status = beta.succeed(inside(command, service) if service else command)
                  assert "Fallback" not in status, status
              # Gateways resolve with the servers of the uplink.
              beta.succeed(lookup("uplink.physical.test", "idr-etcd-proxy-main") + " | grep 192.168.1.1")
              assert queries("uplink.physical.test")

          def fetch(port):
              return f"curl -fsS --max-time 3 http://192.168.1.2:{port}/"
          alpha.succeed(fetch(8080), "curl -gfsS --max-time 3 http://[2001:db8:1::2]:8080/")
          alpha.succeed("ip address add 192.168.1.42/24 dev eth1")
          alpha.succeed("ip -6 address add 2001:db8:1::42/128 dev eth1 nodad preferred_lft 0")
          alpha.fail("curl --interface 192.168.1.42 -fsS --max-time 2 http://192.168.1.2:8080/")
          publish_ip = beta.succeed("jq -r .namespaces.app.ipv4 /etc/idr-network/config.json").strip()
          beta.fail(f"ip netns exec physical curl -fsS --max-time 2 http://{publish_ip}:8080/")
          alpha.fail(fetch(8083))
          # Send exchanges on one TCP session across both switches. Also
          # establish new connections to the unchanged HTTP port throughout.
          beta.succeed("systemd-run --unit=echo ip netns exec idr-mesh-app ${pkgs.socat}/bin/socat TCP-LISTEN:8081,reuseaddr,fork EXEC:${pkgs.coreutils}/bin/cat")
          alpha.succeed("systemd-run --unit=continuity ${pkgs.python3}/bin/python3 ${pkgs.writeText "continuity.py" ''
            import socket
            import time
            import urllib.request
            from pathlib import Path

            with socket.create_connection(("192.168.1.2", 8081), timeout=5) as stream:
                while not Path("/run/end-continuity").exists():
                    stream.sendall(b"x")
                    assert stream.recv(1) == b"x"
                    with urllib.request.urlopen("http://192.168.1.2:8080/", timeout=5) as reply:
                        assert reply.read().strip() in (b"beta", b"root")
                    Path("/run/continuity-ready").touch()
                    time.sleep(0.1)
          ''}")
          alpha.wait_until_succeeds("test -e /run/continuity-ready")
          beta.fail("ip link show uplink0")
          pid = beta.succeed("systemctl show -p InvocationID --value app")
          port = beta.succeed("ip netns exec idr-mesh-app wg show idr-mesh listen-port").strip()
          beta.succeed(f"ip netns exec physical ss -uln 'sport = :{port}' | grep ':{port} '")
          beta.fail(f"ss -uln 'sport = :{port}' | grep ':{port} '")
          alpha.wait_until_succeeds("ssh-keyscan -T 2 192.168.1.2 2>/dev/null | grep ssh-")

          def check_ssh_sources(restricted):
              for prefix in ["192.168.1.", "2001:db8:1::"]:
                  alpha.succeed(f"nc -z -w 2 -s {prefix}1 {prefix}2 22")
                  other = f"nc -z -w 2 -s {prefix}42 {prefix}2 22"
                  if restricted:
                      alpha.fail(other)
                  else:
                      alpha.succeed(other)

          check_ssh_sources(restricted=False)

          def udp(source=60005):
              # Reuse the same five-tuple on both sides of the handoff.
              probe = "${pkgs.python3}/bin/python3 ${pkgs.writeText "udp-client.py" ''
            import socket
            import sys

            with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
                sock.settimeout(3)
                sock.bind(("192.168.1.1", int(sys.argv[1])))
                sock.connect(("192.168.1.2", 8086))
                sock.send(b"packet")
                print(sock.recv(128).decode())
          ''}"
              return alpha.succeed(f"{probe} {source}").strip()

          # TURN relays can also send first from their published port.
          datagrams = "${pkgs.python3}/bin/python3 ${pkgs.writeText "udp-receiver.py" ''
            import select
            import socket
            import sys

            name = sys.argv[1]
            udp = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            udp.bind(("", 8086))
            control = socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM)
            control.bind("/run/test-udp-" + name)
            while True:
                for sock in select.select([udp, control], [], [])[0]:
                    data, peer = sock.recvfrom(1024)
                    if sock == control:
                        udp.sendto(b"hello", ("192.168.1.1", int(data)))
                    else:
                        udp.sendto(name.encode() + b"-" + data, peer)
          ''}"
          beta.succeed(f"systemd-run --unit=root-datagrams {datagrams} root")
          beta.succeed(f"systemd-run --unit=mesh-datagrams ip netns exec idr-mesh-app {datagrams} mesh")

          def public_source(sender, port):
              cmd = "${pkgs.python3}/bin/python3 ${pkgs.writeText "udp-peer.py" ''
            from pathlib import Path
            import socket
            import sys

            port = int(sys.argv[1])
            s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            s.bind(("", port))
            Path(f"/run/peer-{port}-ready").touch()
            data, (_, source) = s.recvfrom(128)
            assert data == b"hello"
            Path(f"/run/peer-{port}-source").write_text(str(source))
          ''}"
              alpha.succeed(f"systemd-run --unit=peer-{port} {cmd} {port}")
              alpha.wait_until_succeeds(f"test -f /run/peer-{port}-ready")
              beta.succeed(f"echo {port} | ${pkgs.socat}/bin/socat -u - UNIX-SENDTO:/run/test-udp-{sender}")
              return int(alpha.wait_until_succeeds(f"cat /run/peer-{port}-source", timeout=10))
          # Reproduce the running physical.rootLink configuration.
          beta.succeed(
              "systemctl stop idr-networkd",
              "ip link add idr-physical address 02:69:64:72:00:01 type veth peer name idr-root address 02:69:64:72:00:02 netns physical",
              "ip link set idr-physical group 4271 up",
              "ip -n physical link set idr-root up",
          )
          for flag, src, gateway, bits in [("-4", "10.202.0.1", "10.202.0.0", 31), ("-6", "fd1d:7068:7973::2", "fd1d:7068:7973::1", 126)]:
              beta.succeed(
                  f"ip addr add {src}/{bits} dev idr-physical",
                  f"ip -n physical addr add {gateway}/{bits} dev idr-root",
                  f"ip {flag} route add default via {gateway} dev idr-physical table 4271",
                  f"ip {flag} rule add pref 4271 from {src} table 4271",
                  f"ip {flag} rule add pref 32768 ipproto udp table 4271",
              )
          agent = beta.succeed("systemctl show -p InvocationID --value idr-mesh-agent")
          resolvers = "systemctl show -p InvocationID --value systemd-resolved idr-physical-resolved"
          resolver_ids = beta.succeed(resolvers)
          stub = "stat -L -c %i /etc/resolv.conf"
          old_stub = beta.succeed(stub)
          beta.succeed("ip -n physical route | grep 198.51.100.0/24")
          booted_networkd = beta.succeed("systemctl show idr-physical-networkd -p InvocationID --value")
          beta.succeed("/run/booted-system/specialisation/migration/bin/switch-to-configuration test")
          beta.succeed("ip -n physical route | grep 203.0.113.0/24")
          beta.fail("ip -n physical route | grep 198.51.100.0/24")
          networkd = beta.succeed("systemctl show idr-physical-networkd -p InvocationID --value")
          assert networkd != booted_networkd
          ${time.switched}
          beta.wait_for_unit("sshd.service")
          beta.fail("systemctl is-active sshd.socket")
          check_ssh_sources(restricted=True)
          alpha.succeed("ssh-keyscan -T 3 -t ed25519 192.168.1.2 2>/dev/null | grep ssh-")
          alpha.succeed("ssh-keyscan -T 3 -t ed25519 2001:db8:1::2 2>/dev/null | grep ssh-")
          assert beta.succeed("systemctl show -p InvocationID --value idr-mesh-agent") == agent
          for flag in ("-4", "-6"):
              beta.fail(f"ip {flag} rule show | grep 'lookup 4271'")
          beta.succeed("ip link show idr-physical | grep idr-network-")
          check_probe("/run/netns/physical")
          beta.succeed("getent ahostsv4 root-http.test | grep -F 127.0.0.1")
          for host in ("root-http.test", "second-http.test"):
              assert beta.succeed(inside(f"curl --noproxy '*' -fsS --max-time 3 http://{host}:8084/", "probe")).strip() == "root"
          with subtest("reload separate DNS delegates for root and physical"):
              assert beta.succeed(resolvers) == resolver_ids
              assert beta.succeed(stub) != old_stub
              beta.succeed("grep -F 'search corp.example' /etc/resolv.conf", lookup(f"{instances['alpha']['id']}.mesh", "app"))
              root_domains = beta.succeed("resolvectl domain")
              physical_domains = beta.succeed(inside("resolvectl domain", "probe"))
              assert "~." in root_domains and "~split.physical.test" not in root_domains, root_domains
              assert "~." not in physical_domains and "~split.physical.test" in physical_domains, physical_domains
              beta.wait_until_succeeds(inside("getent ahostsv4 split.physical.test | grep 192.168.1.1", "probe"))
              beta.wait_until_succeeds(inside("getent ahostsv4 physical.test | grep 192.168.1.1", "probe"))
          assert alpha.wait_until_succeeds(fetch(8083)).strip() == "root"
          assert public_source("root", 60006) == 8086
          assert public_source("mesh", 60007) != 8086
          assert udp() == "root-packet"
          assert alpha.succeed("curl -gfsS --max-time 3 http://[2001:db8:1::2]:8083/").strip() == "root"
          beta.succeed("ping -6 -c1 2001:db8:1::1")
          beta.succeed("ip route get 1.1.1.1 | grep idr-physical", "ping -c1 192.168.1.1")
          with subtest("attached clients use only their granted forwarding path"):
              for net, link, subnet in [("", "guests", "198.18.0"), ("-n physical", "hotspot", "198.18.1")]:
                  beta.succeed(
                      f"ip netns add {link}",
                      f"ip {net} link add {link} type veth peer name client netns {link}",
                      f"ip {net} addr add {subnet}.1/24 dev {link}",
                      f"ip {net} link set {link} up",
                      f"ip -n {link} addr add {subnet}.2/24 dev client",
                      f"ip -n {link} link set client up",
                      f"ip -n {link} route add default via {subnet}.1",
                      f"ip netns exec {link} ping -c1 -W2 192.168.1.1",
                      f"ip -n {link} addr add {subnet}.3/24 dev client",
                  )
                  beta.fail(f"ip netns exec {link} ping -I {subnet}.3 -c1 -W1 192.168.1.1")
          with subtest("the host reaches the local VMs on its bridge, and they reach each other"):
              vms = {"vm-a": "${nodes.beta.idr.qemu.networkPrefix}::a", "vm-b": "${nodes.beta.idr.qemu.networkPrefix}::b"}
              lab = "${top.idr-lib.lab.networkPrefix nodes.beta.idr.qemu.networkPrefix}::b"
              # Another component of a host can pass bridged packets to its firewall.
              beta.succeed("modprobe br_netfilter")
              for name, address in vms.items():
                  beta.succeed(
                      f"ip netns add {name}",
                      f"ip link add {name} type veth peer name eth0 netns {name}",
                      f"ip link set {name} master idr0 up",
                      f"ip -n {name} addr add {address}/48 dev eth0 nodad",
                      f"ip -n {name} link set eth0 up",
                  )
              beta.succeed(f"ip -n vm-b addr add {lab}/48 dev eth0 nodad")
              for address in [*vms.values(), lab]:
                  beta.wait_until_succeeds(f"ping -6 -c1 -W2 {address}", timeout=30)
              beta.succeed("systemd-run --unit=vm-listener ip netns exec vm-b ${pkgs.socat}/bin/socat TCP6-LISTEN:8090,reuseaddr,fork EXEC:${pkgs.coreutils}/bin/cat")
              beta.wait_until_succeeds(f"echo vm | ip netns exec vm-a ${pkgs.socat}/bin/socat -T2 - TCP6:[{vms['vm-b']}]:8090 | grep -Fx vm", timeout=30)
              beta.succeed("systemctl stop vm-listener", "ip netns delete vm-a", "ip netns delete vm-b", "rmmod br_netfilter")
          beta.wait_until_succeeds("getent ahostsv4 physical.test | grep 192.168.1.1")
          beta.fail("ip address show idr-dns | grep 192.0.2.87", "ip -n physical address show idr-dns | grep 192.0.2.87")
          with subtest("DNS delegates survive replacement of both DNS links"):
              beta.succeed("ip link delete idr-dns", "ip -n physical link delete idr-dns")
              beta.wait_until_succeeds("ip link show idr-dns", timeout=30)
              beta.wait_until_succeeds("ip -n physical link show idr-dns", timeout=30)
              beta.wait_until_succeeds("getent ahostsv4 repaired.physical.test | grep 192.168.1.1")
              beta.wait_until_succeeds(inside("getent ahostsv4 repaired.split.physical.test | grep 192.168.1.1", "probe"))
              assert beta.succeed(resolvers) == resolver_ids
          with subtest("a gateway and root resolve external names through their declared upstream"):
              for name, service in [("gateway.physical.test", "app"), ("host.physical.test", None)]:
                  beta.succeed(lookup(name, service) + " | grep 192.168.1.1")
                  assert queries(name)
          assert beta.succeed("systemctl show -p InvocationID --value app") == pid
          # Move one published port to a ready workload. Keep an HTTP/1.1
          # connection to the host listener open until new clients reach mesh.
          beta.succeed("systemd-run --unit=mesh-http ip netns exec idr-mesh-app ${lib.getExe pkgs.busybox} httpd -f -p [::]:8083 -h ${pkgs.writeTextDir "index.html" "mesh"}")
          alpha.succeed("systemd-run --unit=drain ${pkgs.python3}/bin/python3 ${pkgs.writeText "drain.py" ''
            from http.client import HTTPConnection
            from pathlib import Path
            import time

            http = HTTPConnection("192.168.1.2", 8083, timeout=5)
            http.connect()
            stream = http.sock
            while not Path("/run/drained").exists():
                http.request("GET", "/")
                assert http.getresponse().read() == b"root" and http.sock is stream
                fresh = HTTPConnection("192.168.1.2", 8083, timeout=0.5)
                fresh.request("GET", "/")
                assert fresh.getresponse().read() in (b"root", b"mesh")
                fresh.close()
                Path("/run/draining").touch()
                time.sleep(0.1)
          ''}")
          alpha.wait_until_succeeds("test -e /run/draining")
          beta.succeed("/run/booted-system/specialisation/ingressOnly/bin/switch-to-configuration test")
          beta.wait_for_unit("sshd.socket")
          check_ssh_sources(restricted=True)
          assert "~split.physical.test" not in beta.succeed(inside("resolvectl domain", "idr-physical-resolved"))
          assert "~." not in beta.succeed("resolvectl domain")
          check_probe("/run/idr-mesh-netns/app/namespace")
          beta.wait_until_succeeds(request("alpha", "probe"))
          beta.succeed(inside("curl -gfsS http://[::1]:8080/", "probe"))
          beta.succeed("systemctl restart probe")
          beta.succeed(request("alpha", "probe"))
          beta.fail("ip route get 192.168.1.1 ipproto tcp", "ping -c1 -W1 192.168.1.1")
          beta.succeed('test -z "$(ip -4 route show default)"')
          assert udp(60006) == "mesh-packet"
          assert udp() == "mesh-packet"
          assert alpha.succeed(fetch(8083)).strip() == "mesh"
          assert alpha.succeed(fetch(8084)).strip() == "root"
          assert beta.succeed("systemctl show idr-physical-networkd -p InvocationID --value") == networkd
          beta.fail("ip -n physical route | grep 203.0.113.0/24")
          beta.succeed("systemctl restart systemd-resolved")
          assert alpha.succeed(fetch(8084)).strip() == "root"
          alpha.succeed("touch /run/drained")
          alpha.wait_until_fails("systemctl is-active --quiet drain")
          alpha.succeed("test $(systemctl show drain --property=Result --value) = success")
          # Hand off the last mesh publications in the other direction.
          # The TCP echo stream must keep its veth until it drains.
          beta.succeed("systemd-run --unit=root-destination ${lib.getExe pkgs.busybox} httpd -f -p [::]:8080 -h ${pkgs.writeTextDir "index.html" "root"}")
          beta.succeed("/run/booted-system/specialisation/drainLast/bin/switch-to-configuration test")
          check_ssh_sources(restricted=False)
          check_probe("/proc/1/ns/net")
          beta.fail(inside("ip link show idr-mesh", "probe"))
          assert alpha.succeed(fetch(8080)).strip() == "root"
          assert udp() == "root-packet"
          with subtest("root with a route but no upstream sends no query"):
              beta.succeed("ping -c1 192.168.1.1")
              beta.fail(lookup("routed.physical.test"))
              assert queries("routed.physical.test") == []
          alpha.succeed("touch /run/end-continuity")
          alpha.wait_until_fails("systemctl is-active --quiet continuity")
          alpha.succeed("test $(systemctl show continuity --property=Result --value) = success")
          # Expire closed HTTP connections without waiting for TCP TIME_WAIT.
          beta.succeed("ip netns exec physical ${pkgs.conntrack-tools}/bin/conntrack -D -p tcp --state TIME_WAIT || true")
          beta.wait_until_fails("ip -n idr-mesh-app link show idr-uplink", timeout=150)
          beta.succeed("/run/booted-system/bin/switch-to-configuration test")
          beta.fail("ip link show idr-physical", "ip route get 1.1.1.1")
          alpha.fail(fetch(8083))
          alpha.succeed(fetch(8080), request("beta"))
          assert beta.succeed("systemctl show -p InvocationID --value app") == pid

          # Registration follows the declaration even while no service uses it.
          check_probe("/run/idr-mesh-netns/app/namespace")
          beta.succeed("systemctl stop app", request("alpha", "probe"))
          beta.succeed("systemctl stop probe")
          beta.succeed("systemctl is-active idr-mesh-netns@app", "test -e /run/idr-mesh-agent/registered/app")
          beta.succeed("systemctl start probe")
          check_probe("/run/idr-mesh-netns/app/namespace")
          beta.wait_until_succeeds(request("alpha", "probe"))
          beta.fail("systemctl is-active app")
          with subtest("rollback releases the old root link names and policy"):
              beta.succeed("/run/booted-system/specialisation/migration/bin/switch-to-configuration test")
              beta.succeed("systemctl stop idr-networkd", "ping -c1 192.168.1.1")
              beta.succeed("systemctl stop idr-network-hosts")
              beta.fail("ip route get 192.168.1.1", "ip netns exec physical nft list table inet idr_network")
              beta.succeed("ip link add idr-physical address 02:69:64:72:00:01 type veth peer name idr-root address 02:69:64:72:00:02 netns physical")
        '';
    });
  };
}
