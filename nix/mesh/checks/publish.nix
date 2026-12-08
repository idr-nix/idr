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
          networking.interfaces.eth1.ipv6.addresses = [
            {
              inherit (host) address;
              prefixLength = 64;
            }
          ];
          system.services.front = lib.mkIf (name == "alpha") {
            imports = [top.self.modules.service.mesh];
            idr.mesh = {
              id = "555555555555";
              publish = [
                {
                  proto = "tcp";
                  port = 8443;
                }
                {
                  proto = "udp";
                  port = 8443;
                }
                # Only for beta's IPv4 address.
                {
                  proto = "udp";
                  port = 8444;
                  sources = ["192.168.1.2/32"];
                }
              ];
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
            };
            process.argv = [(lib.getExe' guestPkgs.coreutils "sleep") "infinity"];
            systemd.service = {
              wantedBy = lib.mkOverride 900 [];
              serviceConfig.DynamicUser = true;
            };
          };
          # beta's instances weigh 3 for their peers.
          system.services.app.idr.mesh.weight = lib.mkIf (name == "beta") 3;
          # A workload with internet access, which beta stands in for, also
          # for names.
          idr.mesh.internet.nameservers = ["2001:db8:1::2"];
          system.services.outbound = lib.mkIf (name == "alpha") {
            imports = [top.self.modules.service.mesh];
            idr.mesh = {
              id = "777777777777";
              onResolversChange = "restart";
              internet = {
                enable = true;
                allow = [
                  {
                    proto = "tcp";
                    port = {
                      from = 8080;
                      to = 8081;
                    };
                  }
                ];
              };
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
          # internet access, and adds a resolver.
          specialisation = lib.mkIf (name == "alpha") {
            ports.configuration.idr.mesh.internet.nameservers = lib.mkForce ["2001:db8:1::2" "192.168.1.2"];
            ports.configuration.system.services = {
              front.idr.mesh.publish = lib.mkForce [
                {
                  proto = "tcp";
                  port = {
                    from = 8443;
                    to = 8444;
                  };
                }
              ];
              app.idr.mesh = {
                publish = [
                  {
                    proto = "tcp";
                    port = 8080;
                  }
                ];
                internet = {
                  enable = true;
                  allow = [
                    {
                      proto = "tcp";
                      port = 8081;
                    }
                  ];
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
          alpha.wait_for_unit("idr-mesh-publish@front.service")

          def target(address):
              return f"[{address}]" if ":" in address else address

          def echo(transport, address, port=8443):
              timeout = ",connect-timeout=2" if transport == "TCP" else ""
              return f"echo ping | socat -T 3 - {transport}:{target(address)}:{port}{timeout} | grep ."

          def link_address(family, service="front"):
              return alpha.succeed(
                  f"ip netns exec idr-mesh-{service} ip -json {family} address show dev idr-publish"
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
                  assert alpha.succeed(echo("TCP", address)).strip() != ""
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
              host_end = alpha.succeed(
                  "ip -json -details link show"
                  + " | jq -r '.[] | select((.ifalias // \"\") | startswith(\"idr-mesh-publish-\")) | .ifname'"
              ).strip()
              assert host_end.startswith("idrp"), host_end
              for address in ["2001:db8:1::2", "192.168.1.2", "2001:db8:1::1", "192.168.1.1"]:
                  alpha.fail(inside(
                      f"curl --fail --silent --max-time 4 'http://{target(address)}:8081/'", "front"
                  ))
              for family in ["-6", "-4"]:
                  gateway = alpha.succeed(
                      f"ip netns exec idr-mesh-front ip -json {family} route show default | jq -r '.[0].gateway'"
                  ).strip()
                  alpha.fail(inside(f"curl --fail --silent --max-time 4 'http://{target(gateway)}:8081/'", "front"))

          with subtest("internet access reaches the allowed ports, also by name, and nothing else"):
              alpha.succeed("systemctl start outbound.service")
              alpha.wait_for_unit("idr-mesh-publish@outbound.service")
              for host in ["internet.test", "[2001:db8:1::2]", "192.168.1.2"]:
                  reply = alpha.wait_until_succeeds(inside(
                      f"curl --fail --silent --max-time 4 'http://{host}:8081/'", "outbound"
                  ), timeout=30)
                  assert reply.strip() == "reachable", reply
              # Open, but not allowed.
              alpha.succeed("curl --fail --silent --max-time 4 'http://[2001:db8:1::2]:8090/'")
              alpha.fail(inside("curl --fail --silent --max-time 4 'http://[2001:db8:1::2]:8090/'", "outbound"))

          with subtest("the link follows the workload"):
              alpha.succeed("systemctl stop front.service")
              alpha.wait_until_fails(f"ip link show dev {host_end}")
              # Its further unit and placeholder go with it.
              alpha.wait_until_fails("systemctl is-active front-helper.service")
              alpha.wait_until_fails("systemctl is-active idr-mesh-ipv4-front.service")
              state = alpha.succeed("systemctl show idr-mesh-publish@front.service --property=ActiveState --value")
              assert state.strip() == "inactive", state
              beta.fail(echo("TCP", "2001:db8:1::1"))
              alpha.succeed("systemctl start front.service")
              alpha.wait_for_unit("idr-mesh-publish@front.service")
              published_works()
              alpha.succeed("systemctl restart idr-mesh-publish@front.service")
              alpha.wait_for_unit("front.service")
              published_works()

          with subtest("changing published ports restarts nothing"):
              units = ["front", "app", "idr-mesh-publish@front", "idr-mesh-publish@app"]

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

              before = invocations()
              outbound = main_pid("outbound")
              alpha.succeed("/run/booted-system/specialisation/ports/bin/switch-to-configuration test", timeout=180)
              assert invocations() == before
              # outbound restarts for its new resolver, after the copy, and app
              # keeps running.
              assert main_pid("outbound") != outbound
              assert "192.168.1.2" in alpha.succeed(inside("cat /etc/resolv.conf", "outbound"))
              copied = int(alpha.succeed("stat -c %Y /run/idr-mesh-resolv/outbound.conf"))
              started = int(alpha.succeed('date -d "$(systemctl show outbound.service --property=ExecMainStartTimestamp --value)" +%s'))
              assert copied <= started, (copied, started)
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

              alpha.succeed("/run/booted-system/bin/switch-to-configuration test", timeout=180)
              assert invocations() == before
              assert "gateway-only.test" not in app_hosts()
              alpha.fail("ip netns exec idr-mesh-app ip link show dev idr-publish")
              assert "2001:db8:1::2" not in alpha.succeed(inside("cat /etc/resolv.conf", "app"))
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

          with subtest("a link that fails while the workload runs comes back by itself"):
              link = "/run/systemd/system/idr-mesh-publish@front.service.d"
              alpha.succeed(f"mkdir -p {link} && printf '[Service]\\nExecStartPre=/run/current-system/sw/bin/false\\n' > {link}/fail.conf && systemctl daemon-reload")
              alpha.fail("systemctl restart idr-mesh-publish@front.service")
              # Only a start needs the steps: the running workload reloads.
              alpha.succeed("systemctl reload front.service")
              alpha.succeed(f"rm -r {link} && systemctl daemon-reload")
              alpha.wait_until_succeeds("systemctl is-active --quiet idr-mesh-publish@front.service", timeout=60)
              alpha.succeed("systemctl is-active --quiet front.service")
              published_works()

          with subtest("a link whose reload fails comes back by itself"):
              # The link cannot read its ports while the bind mount lasts.
              alpha.succeed("printf broken > /tmp/front.json && mount --bind /tmp/front.json /etc/idr-mesh/publish/front.json")
              alpha.fail("systemctl reload idr-mesh-publish@front.service")
              alpha.fail("test -e /run/idr-mesh-steps/front/publish")
              alpha.succeed("umount /etc/idr-mesh/publish/front.json")
              alpha.wait_until_succeeds("systemctl is-active --quiet idr-mesh-publish@front.service && test -e /run/idr-mesh-steps/front/publish", timeout=60)
              published_works()

          with subtest("a workload stopped by hand stays stopped"):
              break_preparation()
              alpha.succeed("systemctl stop front.service")
              repair_preparation()
              alpha.sleep(15)
              alpha.fail("systemctl is-active --quiet front.service")
        '';
    });
  };
}
