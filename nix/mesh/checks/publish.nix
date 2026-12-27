top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    guestPkgs = pkgs.pkgsLinux;
    socat = lib.getExe guestPkgs.socat;
    hosts = {
      alpha.address = "2001:db8:1::1";
      beta.address = "2001:db8:1::2";
    };
    # Answers each connection or datagram with the client's address, on a
    # published and an unpublished port.
    echo = guestPkgs.writeShellScript "mesh-publish-echo" ''
      for proto in TCP6 UDP6; do
        for port in 8443 8444; do
          ${socat} -T 5 "$proto-LISTEN:$port,ipv6only=0,fork,reuseaddr" SYSTEM:'echo "$SOCAT_PEERADDR"' &
        done
      done
      wait -n
    '';
    probeRoot = guestPkgs.writeTextDir "index.html" "reachable";
  in {
    checks.mesh-publish = pkgs.testers.runNixOSTest ({meshFixture, ...}: {
      imports = [(lib.modules.importApply ./fixture.nix {inherit top;})];
      name = "mesh-publish";

      defaults = {
        environment.systemPackages = [guestPkgs.socat];
        networking.firewall.filterForward = true;
        # 8090 is open too, but outside the internet access tested below.
        networking.firewall.allowedTCPPorts = [8081 8090];
        systemd.services = lib.listToAttrs (map (port:
          lib.nameValuePair "mesh-publish-host-probe-${port}" {
            wantedBy = ["multi-user.target"];
            serviceConfig = {
              ExecStart = "${lib.getExe guestPkgs.busybox} httpd -f -p [::]:${port} -h ${probeRoot}";
              DynamicUser = true;
            };
          }) ["8081" "8090"]);
      };

      nodes =
        lib.mapAttrs (name: host: {
          networking.hosts."192.168.1.2" = ["gateway-only.test"];
          idr.network.namespaces = lib.optionalAttrs (name == "alpha") {
            jobs.links.front.names = ["front.test"];
          };
          networking.interfaces.eth1.ipv6.addresses = [
            {
              inherit (host) address;
              prefixLength = 64;
            }
          ];
          system.services.front = lib.mkIf (name == "alpha") {
            imports = [top.self.modules.service.mesh];
            idr.network.links.physical.publish = {
              handoff = {
                proto = "tcp";
                sources = top.idr-lib.allNetworks;
                port = 8445;
              };
              https = {
                proto = "tcp";
                sources = top.idr-lib.allNetworks;
                port = 8443;
              };
              http3 = {
                proto = "udp";
                sources = top.idr-lib.allNetworks;
                port = 8443;
              };
              # Only for beta's IPv4 address.
              restricted = {
                proto = "udp";
                port = 8444;
                sources = ["192.168.1.2/32"];
              };
            };
            idr.mesh = {
              id = "555555555555";
              ipv4Placeholder = true;
              units = ["helper"];
            };
            process.argv = [echo];
            systemd.service = {
              wantedBy = lib.mkOverride 900 [];
              serviceConfig = {
                DynamicUser = true;
                ExecReload = "/run/current-system/sw/bin/true";
              };
            };
            systemd.services.helper = {
              serviceConfig = {
                ExecStart = "${lib.getExe' guestPkgs.coreutils "sleep"} infinity";
                DynamicUser = true;
              };
            };
          };
          # Replicas on both machines, of which one holds the lease.
          system.services.leader = {
            imports = [top.self.modules.service.mesh];
            idr.mesh = {
              id = "666666666666";
              leases = ["one"];
              shared = ["tasks" "jobs"];
              acknowledgements = lib.genAttrs ["tasks" "jobs"] (_: {
                lease = "one";
                removeField = "pending";
              });
            };
            process.argv = [(lib.getExe' guestPkgs.coreutils "sleep") "infinity"];
            systemd.service = {
              wantedBy = lib.mkOverride 900 [];
              serviceConfig.DynamicUser = true;
              serviceConfig.RuntimeDirectory = ["leader" "leader-work"];
            };
          };
          # beta's instances weigh 3 for their peers.
          system.services.app.idr.mesh.weight = lib.mkIf (name == "beta") 3;
          # A workload with internet access, which beta stands in for, also
          # for names.
          idr.network.dns.nameservers = ["2001:db8:1::2"];
          # As many ports as alpha's workloads need.
          idr.mesh.portRange.to = lib.mkIf (name == "alpha") 30005;
          system.services.outbound = lib.mkIf (name == "alpha") {
            idr.network.onResolversChange = "restart";
            imports = [top.self.modules.service.mesh];
            idr.network.dns.upstream = "physical";
            idr.network.links.physical.routes = top.idr-lib.uplinkRoutes {
              web = {
                proto = "tcp";
                port = {
                  from = 8080;
                  to = 8081;
                };
              };
            };
            idr.mesh = {
              id = "777777777777";
            };
            process.argv = [(lib.getExe' guestPkgs.coreutils "sleep") "infinity"];
            systemd.service = {
              wantedBy = lib.mkOverride 900 [];
              serviceConfig.DynamicUser = true;
            };
          };
          services.coredns = lib.mkIf (name == "beta") {
            enable = true;
            config = ''
              internet.test:53 {
                hosts {
                  2001:db8:1::2 internet.test
                  192.168.1.2 internet.test
                }
              }
            '';
          };
          networking.firewall.allowedUDPPorts = lib.mkIf (name == "beta") [53];
          # Leaves port 53 to CoreDNS.
          services.resolved.settings.Resolve.DNSStubListener = lib.mkIf (name == "beta") false;
          # Changes front's ports to a range, gives app its first one and
          # internet access, adds a resolver, and moves the mesh to other ports.
          specialisation = lib.mkIf (name == "alpha") {
            ipv6.configuration.system.services.jobs = {
              imports = [top.self.modules.service.mesh];
              idr.mesh.id = "888888888888";
              systemd.service.wantedBy = lib.mkOverride 900 [];
            };
            ipv6.configuration.system.services.front.idr.network.links.physical.publish = {
              https.enable = false;
              http3.enable = false;
              restricted.enable = false;
              handoff = {
                sources = lib.mkForce ["::/0"];
                address = "2001:db8:1::1";
              };
            };
            ports.configuration.idr.network.dns.nameservers = lib.mkForce ["2001:db8:1::2" "192.168.1.2"];
            ports.configuration.idr.mesh.portRange = {
              from = 30004;
              to = lib.mkForce 30009;
            };
            ports.configuration.system.services = {
              front.idr.network.links.physical.publish = lib.mkForce {
                range = {
                  proto = "tcp";
                  sources = top.idr-lib.allNetworks;
                  port = {
                    from = 8443;
                    to = 8444;
                  };
                };
              };
              app.idr.network = {
                dns.upstream = "physical";
                links.physical.publish.web = {
                  proto = "tcp";
                  sources = top.idr-lib.allNetworks;
                  port = 8080;
                };
                links.physical.routes = top.idr-lib.uplinkRoutes {
                  web = {
                    proto = "tcp";
                    port = 8081;
                  };
                };
              };
            };
          };
        })
        hosts;

      testScript =
        meshFixture.script
        + ''
          import ipaddress

          setup_mesh()
          alpha.succeed("systemctl start front.service")
          alpha.wait_for_unit("front.service")


          def target(address):
              return f"[{address}]" if ":" in address else address

          def echo(transport, address, port=8443):
              # By default socat sends a second, empty datagram at EOF.
              option = ",connect-timeout=2" if transport == "TCP" else ",shut-none"
              return f"echo ping | socat -T 3 - {transport}:{target(address)}:{port}{option} | grep ."

          def link_address(family, service="front"):
              return alpha.succeed(
                  f"ip netns exec idr-mesh-{service} ip -json {family} address show dev idr-local"
                  + " | jq -r '.[0].addr_info[0].local'"
              ).strip()

          # socat prints the full address, IPv4 clients mapped into IPv6.
          def peer(reply):
              address = ipaddress.ip_address(reply.strip().strip("[]"))
              return getattr(address, "ipv4_mapped", None) or address

          def published_works():
              for address, client in [("2001:db8:1::1", "2001:db8:1::2"), ("192.168.1.1", "192.168.1.2")]:
                  for transport in ["TCP", "UDP"]:
                      reply = beta.wait_until_succeeds(echo(transport, address), timeout=30)
                      assert peer(reply) == ipaddress.ip_address(client), f"{transport} to {address} saw {reply!r}"

          with subtest("published ports reach the workload with the client's address"):
              published_works()

          with subtest("only published ports reach the workload"):
              for address in ["2001:db8:1::1", "192.168.1.1"]:
                  beta.fail(echo("TCP", address, 8444))
              for family in ["-6", "-4"]:
                  address = link_address(family)
                  # Publishing permits only external traffic.
                  alpha.fail(echo("TCP", address))
                  alpha.fail(echo("TCP", address, 8444))

          with subtest("a port open to some sources reaches the workload from them only"):
              reply = beta.wait_until_succeeds(echo("UDP", "192.168.1.1", 8444), timeout=30)
              assert peer(reply) == ipaddress.ip_address("192.168.1.2"), reply
              beta.fail(echo("UDP", "2001:db8:1::1", 8444))
              beta.fail(echo("TCP", "192.168.1.1", 8444))
              alpha.fail(echo("UDP", link_address("-4"), 8444))

          with subtest("a workload has its placeholder IPv4 address and further units"):
              placeholder = alpha.succeed(
                  "ip netns exec idr-mesh-front ip -json -4 address show dev idr-ipv4 | jq -r '.[0].addr_info[0].local'"
              ).strip()
              assert placeholder == "192.0.0.8", placeholder
              alpha.wait_for_unit("front-helper.service")
              namespaces = {
                  unit: alpha.succeed(
                      f"readlink /proc/$(systemctl show {unit}.service --property=MainPID --value)/ns/net"
                  ).strip()
                  for unit in ["front", "front-helper"]
              }
              assert namespaces["front"] == namespaces["front-helper"], namespaces
              # A restart of the main unit leaves the further unit running.
              helper = alpha.succeed("systemctl show front-helper.service --property=InvocationID --value").strip()
              alpha.succeed("systemctl restart front.service")
              alpha.wait_for_unit("front.service")
              after = alpha.succeed("systemctl show front-helper.service --property=InvocationID --value").strip()
              assert after == helper, (helper, after)
              alpha.succeed(inside("test -r /etc/resolv.conf", "front-helper"))
              alpha.fail("ip netns exec idr-mesh-app ip link show dev idr-ipv4")

          with subtest("a workload reads the host's public addresses and its peers' instances"):
              host = json.loads(alpha.succeed(inside("cat /run/idr-mesh/host/addresses.json")))
              assert host["publicAddresses"] == ["192.168.1.1"], host
              peers_file = f"/run/idr-mesh/peers/{instances['beta']['id']}.json"
              alpha.wait_until_succeeds(inside(f"jq -e '.instances | length == 1' {peers_file}"), timeout=60)
              listed = json.loads(alpha.succeed(inside(f"cat {peers_file}")))["instances"][0]
              assert listed["weight"] == 3 and listed["address"].startswith(mesh_prefix), listed
              assert alpha.succeed(inside("ls /run/idr-mesh/peers")).split() == [f"{instances['beta']['id']}.json"]

          with subtest("one instance at a time holds a lease"):
              def holds(machine):
                  state = json.loads(machine.succeed(inside("cat /run/idr-mesh/leases/one.json", "leader")))
                  return state["held"] and state["until"] > int(machine.succeed("date +%s"))

              for machine in [alpha, beta]:
                  machine.succeed("systemctl start leader.service")
                  wait_registered(machine, "leader")
              found = {}

              def one_holds(_):
                  found.update(alpha=holds(alpha), beta=holds(beta))
                  return list(found.values()).count(True) == 1

              retry(one_holds, timeout_seconds=60)
              holder, other = (alpha, beta) if found["alpha"] else (beta, alpha)

              with subtest("only the lease holder can acknowledge a shared value's current revision"):
                  base = f"{scope}666666666666/shared/"
                  payload = {"pending": True, "items": [1, 2]}
                  for key in ["tasks", "jobs"]:
                      alpha.succeed(admin + f"put {base}{key} '{json.dumps(payload)}'")

                  def revision(machine, key):
                      path = f"/run/idr-mesh/shared/666666666666/{key}.json"
                      return int(machine.wait_until_succeeds(inside(f"jq -e .revision {path}", "leader"), timeout=30))

                  current = revision(holder, "tasks")
                  assert revision(other, "tasks") == current
                  marker = "/run/leader-work/acknowledged/tasks"
                  for machine, rev in [(other, current), (holder, current - 1)]:
                      machine.succeed(f"mkdir -p {marker}", f"touch {marker}/{rev}",
                                      "systemctl start leader-acknowledge-tasks.service")
                  assert json.loads(alpha.succeed(admin + f"get {base}tasks --print-value-only")) == payload
                  holder.succeed(f"touch {marker}/{current}")
                  alpha.wait_until_succeeds(admin + f"get {base}tasks --print-value-only | jq -e '. == {{items:[1,2]}}'", timeout=30)
                  assert json.loads(alpha.succeed(admin + f"get {base}jobs --print-value-only")) == payload
                  jobs = revision(holder, "jobs")
                  holder.succeed("mkdir -p /run/leader/acknowledged/jobs",
                                 f"touch /run/leader/acknowledged/jobs/{jobs}")
                  alpha.wait_until_succeeds(admin + f"get {base}jobs --print-value-only | jq -e '. == {{items:[1,2]}}'", timeout=30)

              def until(machine):
                  return json.loads(machine.succeed(inside("cat /run/idr-mesh/leases/one.json", "leader")))["until"]

              # The holder renews its lease past its first deadline, and the
              # other instance does not take it.
              first = until(holder)
              holder.wait_until_succeeds(f"test \"$(date +%s)\" -gt {first}", timeout=30)
              assert holds(holder) and until(holder) > first and not holds(other)
              # At once, well within the fixture's 12 s lease TTL.
              holder.succeed("systemctl stop leader.service")
              retry(lambda _: holds(other), timeout_seconds=10)

          with subtest("the workload cannot connect out through the link"):
              alpha.succeed("curl --fail --silent --max-time 4 'http://[2001:db8:1::2]:8081/'")
              host_end = alpha.succeed("jq -r .namespaces.root.links.front.device /etc/idr-network/config.json").strip()
              assert host_end.startswith("idrp"), host_end
              for address in ["2001:db8:1::2", "192.168.1.2", "2001:db8:1::1", "192.168.1.1"]:
                  alpha.fail(inside(
                      f"curl --fail --silent --max-time 4 'http://{target(address)}:8081/'", "front"
                  ))
              for family in ["-6", "-4"]:
                  gateway = alpha.succeed("jq -r .namespaces.root." + ("ipv6" if family == "-6" else "ipv4") + " /etc/idr-network/config.json").strip()
                  alpha.fail(inside(f"curl --fail --silent --max-time 4 'http://{target(gateway)}:8081/'", "front"))

          with subtest("internet access reaches the allowed ports, also by name, and nothing else"):
              alpha.succeed("systemctl start outbound.service")

              for host in ["internet.test", "[2001:db8:1::2]", "192.168.1.2"]:
                  reply = alpha.wait_until_succeeds(inside(
                      f"curl --fail --silent --max-time 4 'http://{host}:8081/'", "outbound"
                  ), timeout=30)
                  assert reply.strip() == "reachable", reply
              # Open, but not allowed.
              alpha.succeed("curl --fail --silent --max-time 4 'http://[2001:db8:1::2]:8090/'")
              alpha.fail(inside("curl --fail --silent --max-time 4 'http://[2001:db8:1::2]:8090/'", "outbound"))

          with subtest("the link remains while the application stops"):
              alpha.succeed("systemctl stop front.service", f"ip link show dev {host_end}")
              alpha.wait_until_fails("systemctl is-active front-helper.service")
              alpha.wait_until_fails("systemctl is-active idr-mesh-ipv4-front.service")
              beta.fail(echo("TCP", "2001:db8:1::1"))
              alpha.succeed("systemctl start front.service")
              published_works()
              alpha.succeed("systemctl restart idr-networkd.service")
              alpha.wait_for_unit("front.service")
              published_works()

          with subtest("changing published ports restarts nothing"):
              units = ["front", "app", "idr-networkd"]

              def invocations():
                  return {
                      unit: alpha.succeed(f"systemctl show {unit}.service --property=InvocationID --value").strip()
                      for unit in units
                  }

              def http(address):
                  return f"curl --fail --silent --max-time 4 'http://{target(address)}:8080/'"

              def app_hosts():
                  return alpha.succeed(inside("cat /etc/hosts", "app"))

              assert "gateway-only.test" not in app_hosts()
              def main_pid(unit):
                  return alpha.succeed(f"systemctl show {unit}.service --property=MainPID --value").strip()

              def answers_probes(port):
                  beta.wait_until_succeeds(f"printf idr-mesh-health-v1 | socat -T2 - UDP4:192.168.1.1:{port} | grep -Fx idr-mesh-health-v1", timeout=30)

              def transports_in(first, last):
                  listen_ports = "for name in app front leader outbound; do ip netns exec idr-mesh-$name wg show idr-mesh listen-port; done"
                  alpha.wait_until_succeeds(f"({listen_ports}) | awk '$1 <= {first} || $1 > {last} {{ outside = 1 }} END {{ exit outside || NR != 4 }}'", timeout=60)
                  assert beta.succeed(request("alpha")).strip() == "alpha"
                  record = f"get {scope}{instances['alpha']['id']}/instances/ --prefix --print-value-only"
                  alpha.wait_until_succeeds(admin + record + f" | jq -e '.port > {first} and .port <= {last}'", timeout=30)
                  answers_probes(first)

              before = invocations()
              outbound = main_pid("outbound")
              def check_jobs(current, previous):
                  alpha.fail(f"test -L /run/netns/{previous}")
                  dns = alpha.succeed("jq -r '.namespaces[\"@dns\"].ipv6' /etc/idr-network/config.json").strip()
                  answer = alpha.wait_until_succeeds(
                      f"ip netns exec {current} ${guestPkgs.dig}/bin/dig +short +time=1 +tries=1 @{dns} front.test AAAA | grep ^fd",
                      timeout=20,
                  ).strip()
                  alpha.succeed(f"ip -n {current} -6 route get {answer} | grep 'dev idrn'")

              check_jobs("idr-jobs", "idr-mesh-jobs")
              with subtest("an active IPv6 session does not retain the withdrawn IPv4 path"):
                  alpha.succeed("systemd-run --unit=echo6 ip netns exec idr-mesh-front ${socat} TCP6-LISTEN:8445,reuseaddr EXEC:${guestPkgs.coreutils}/bin/cat")
                  alpha.wait_until_succeeds("ip netns exec idr-mesh-front ss -lnt | grep :8445", timeout=15)
                  beta.succeed("systemd-run --unit=client6 ${socat} TCP6:[2001:db8:1::1]:8445 'EXEC:${guestPkgs.coreutils}/bin/sleep 120'")
                  connected = "ss -6nt state established 'dport = :8445' | grep 8445"
                  beta.wait_until_succeeds(connected, timeout=15)
                  alpha.succeed("/run/booted-system/specialisation/ipv6/bin/switch-to-configuration test", timeout=180)
                  check_jobs("idr-mesh-jobs", "idr-jobs")
                  alpha.wait_until_succeeds("test -z \"$(ip -n idr-mesh-front -4 -o addr show dev idr-local)\"", timeout=30)
                  beta.succeed(connected, "systemctl stop client6")
              # One of the workloads holds the new port for the health checks,
              # which peers probe now.
              alpha.succeed("ss -Hlun 'sport = :30004' | grep .")
              answers_probes(30000)
              # A moved transport itself tells beta, which reads no registration.
              beta.succeed("systemctl freeze idr-mesh-agent.service")
              alpha.succeed("/run/booted-system/specialisation/ports/bin/switch-to-configuration test", timeout=180)
              check_jobs("idr-jobs", "idr-mesh-jobs")
              assert invocations() == before
              transports_in(30004, 30009)
              beta.succeed("systemctl thaw idr-mesh-agent.service")
              # CoreDNS picks up the upstream change. Its address stays stable.
              assert main_pid("outbound") == outbound
              alpha.succeed("grep -F '192.168.1.2:53' /etc/systemd/system/idr-network-resolver-*.service")
              assert "gateway-only.test" in app_hosts()
              for address in ["2001:db8:1::1", "192.168.1.1"]:
                  for port in [8443, 8444]:
                      beta.wait_until_succeeds(echo("TCP", address, port), timeout=30)
                  beta.fail(echo("UDP", address))
                  assert beta.wait_until_succeeds(http(address), timeout=30).strip() == "alpha"
              # Internet access on app's port does not lead into app's link.
              for family in ["-6", "-4"]:
                  address = link_address(family, "app")
                  alpha.fail(inside(f"curl --fail --silent --max-time 4 'http://{target(address)}:8080/'", "outbound"))
              # app's new internet access needs no restart, also for names.
              reply = alpha.wait_until_succeeds(inside("curl --fail --silent --max-time 4 'http://internet.test:8081/'", "app"), timeout=30)
              assert reply.strip() == "reachable", reply

              # Most ports of the old range are taken until after the deployment.
              for port in range(30001, 30004):
                  alpha.succeed(f"systemd-run --unit=occupied-{port} socat -u UDP6-RECV:{port} /dev/null")
              alpha.wait_until_succeeds("test $(ss -Hlun | grep -c ':3000[1-3] ') = 3", timeout=15)
              status, output = alpha.execute("/run/booted-system/bin/switch-to-configuration test 2>&1", timeout=180)
              assert status == 4 and "units failed: idr-mesh-shared-refresh.service\n" in output, (status, output)
              alpha.succeed("systemctl stop 'occupied-*.service'")
              assert invocations() == before
              transports_in(30000, 30005)
              assert "gateway-only.test" not in app_hosts()
              alpha.fail("ip netns exec idr-mesh-app ip link show dev idr-publish")
              alpha.wait_until_fails(inside("getent ahosts internet.test", "app"), timeout=30)
              for address in ["2001:db8:1::1", "192.168.1.1"]:
                  beta.fail(echo("TCP", address, 8444))
                  beta.fail(http(address))
              published_works()

          # A step that the workload's start needs fails, by a drop-in.
          dropin = "/run/systemd/system/idr-mesh-prepare@front.service.d"

          def break_preparation():
              alpha.succeed(f"mkdir -p {dropin} && printf '[Service]\\nExecStartPre=/run/current-system/sw/bin/false\\n' > {dropin}/fail.conf && systemctl daemon-reload")
              alpha.succeed("systemctl kill --signal=KILL front.service")
              alpha.wait_until_succeeds("systemctl show --property=ActiveState --value idr-mesh-prepare@front.service | grep -qx failed", timeout=60)
              alpha.fail("systemctl is-active --quiet front.service")

          def repair_preparation():
              alpha.succeed(f"rm -r {dropin} && systemctl daemon-reload")

          with subtest("a workload whose start fails on a step it needs restarts once the step works"):
              break_preparation()
              repair_preparation()
              alpha.wait_for_unit("front.service", timeout=60)
              published_works()

          with subtest("a missing link recovers without stopping the workload"):
              alpha.succeed(f"ip link delete dev {host_end}", "systemctl reload front.service")
              alpha.wait_until_succeeds(f"ip link show dev {host_end}", timeout=25)
              alpha.succeed("systemctl is-active --quiet front.service")
              published_works()

          with subtest("an unreadable generation preserves connectivity and retries"):
              file = "/etc/idr-network/config.json"
              alpha.succeed(f"printf broken > /tmp/network.json && mount --bind /tmp/network.json {file}", "systemctl kill -s HUP idr-networkd")
              alpha.wait_until_succeeds("jq -e .state.errors.daemon /run/idr-network/status.json", timeout=20)
              published_works()
              alpha.succeed(f"umount {file}")
              alpha.wait_until_succeeds("idr-network status | jq -e '.observed.errors == {}'", timeout=30)
              published_works()
        '';
    });
  };
}
