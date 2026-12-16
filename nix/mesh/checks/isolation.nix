top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    inherit (pkgs) pkgsLinux;
    hosts = {
      alpha.address = "2001:db8:1::1";
      beta.address = "2001:db8:1::2";
    };
    probe = pkgsLinux.writeScript "mesh-isolation-probe" ''
      #!${lib.getExe' pkgsLinux.busybox "sh"}
      exit_code() { "$@" >/dev/null 2>&1; printf '%s' "$?"; }
      probe_socket() { exit_code ${lib.getExe' pkgsLinux.netcat-openbsd "nc"} -U -z -w 1 "$1"; }
      interface=$(exit_code ${lib.getExe' pkgsLinux.iproute2 "ip"} link set dev idr-mesh down)
      namespace=$(exit_code ${lib.getExe' pkgsLinux.util-linux "unshare"} --net ${lib.getExe' pkgsLinux.coreutils "true"})
      body=$(${lib.getExe pkgsLinux.curl} --noproxy '*' --fail --silent --connect-timeout 2 --max-time 4 http://333333333333.mesh:8080/)
      peer=$?
      printf 'Content-Type: application/json\r\n\r\n'
      exec ${lib.getExe pkgsLinux.jq} -nc --rawfile status /proc/self/status \
        --argjson interfaceChange "$interface" --argjson namespaceChange "$namespace" \
        --arg peerBody "$body" --argjson peerStatus "$peer" \
        --argjson nscdStatus "[$(probe_socket /run/nscd/socket),$(probe_socket /var/run/nscd/socket)]" \
        --argjson userStatus "$(exit_code ${lib.getExe' pkgsLinux.coreutils "id"} -un)" '$ARGS.named'
    '';
    appRoot = pkgsLinux.linkFarm "mesh-isolation-app" [
      {
        name = "index.html";
        path = pkgsLinux.writeText "mesh-isolation-index" "alpha";
      }
      {
        name = "cgi-bin/probe";
        path = probe;
      }
    ];
    probeRoot = pkgsLinux.writeTextDir "index.html" "reachable";
    httpd = root: port: "${lib.getExe pkgsLinux.busybox} httpd -f -p [::]:${toString port} -h ${root}";
    media = {
      proto = "udp";
      port = 9000;
    };
    udpClient = pkgsLinux.writeText "mesh-udp.py" ''
      import socket
      import sys
      import time
      from pathlib import Path

      address, service = sys.argv[1:]
      with socket.socket(socket.AF_INET6, socket.SOCK_DGRAM) as sock:
          sock.settimeout(2)
          for phase in ("before", "withdrawn", "restored"):
              while not Path(f"/run/udp-{phase}").exists():
                  time.sleep(0.1)
              sock.sendto(phase.encode(), (address, 9000))
              try:
                  reply = sock.recv(64)
              except (TimeoutError, PermissionError):
                  reply = b"refused"
              Path(f"/run/udp-{phase}-{service}").write_bytes(reply)
    '';
  in {
    checks.mesh-isolation = pkgs.testers.runNixOSTest ({meshFixture, ...}: {
      imports = [
        (lib.modules.importApply ./fixture.nix {inherit top;})
      ];
      name = "mesh-isolation";

      defaults = {
        environment.systemPackages = [pkgsLinux.dig pkgsLinux.openssl];
        networking.firewall.allowedTCPPorts = [8081];
        systemd.services.mesh-isolation-host-probe = {
          wantedBy = ["multi-user.target"];
          serviceConfig = {
            ExecStart = httpd probeRoot 8081;
            DynamicUser = true;
          };
        };
      };

      nodes =
        lib.mapAttrs (name: host: {
          networking.interfaces.eth1.ipv6.addresses = [
            {
              address = host.address;
              prefixLength = 64;
            }
          ];
          # Keep iptables coverage on the peer without published etcd ports.
          networking.nftables.enable = lib.mkIf (name == "beta") (lib.mkForce false);
          # Instances that a caller attaches, beside the ordinary one of the
          # same service.
          idr.mesh.templates.pod = lib.mkIf (name == "alpha") {
            id = "666666666666";
            peers."555555555555" = {
              psk = meshFixture.secret "psk";
              trust = ["ca"];
            };
          };
          specialisation =
            if name == "alpha"
            then {
              trust.configuration = {
                system.services.app.idr.mesh.peers.${meshFixture.instances.beta.id} = {
                  trust = ["late-ca"];
                  shared = ["late-ca"];
                };
                systemd.services.app.reloadTriggers = ["trust"];
                systemd.services.mesh-isolation-host-probe.environment.REVISION = "trust";
              };
              untrusted.configuration.idr.mesh = {
                # Attached instances may no longer trust the TLS server's CA.
                templates.pod.peers."555555555555".trust = lib.mkForce [];
                # Their running namespaces move into the new range.
                portRange = {
                  from = 40000;
                  to = 40099;
                };
              };
            }
            else {
              named.configuration.system.services.tlsd.idr.mesh.tls.certificates.server.names = lib.mkForce ["tls.example.test" "more.example.test"];
              firewall.configuration.system.services.app.idr.mesh = {
                peers.${meshFixture.instances.alpha.id}.inbound = {
                  media.enable = false;
                  extra = {
                    proto = "tcp";
                    port = {
                      from = 8081;
                      to = 8082;
                    };
                  };
                };
                firewall.input = lib.mkForce "";
              };
              firewall.configuration.system.services.app.idr.network.nftables.tables = lib.mkForce {};
              # A deployment that changes a workload's rules and restarts it:
              # its start finds the new rules.
              firewall.configuration.system.services.tlsd = {
                idr.mesh.peers."666666666666".inbound.extra = {
                  proto = "tcp";
                  port = 8444;
                };
                systemd.service.serviceConfig.ExecStartPre = "+${lib.getExe pkgsLinux.bash} -c '${lib.getExe' pkgsLinux.util-linux "nsenter"} --net=/run/idr-mesh-netns/tlsd/namespace ${lib.getExe pkgsLinux.nftables} list chain inet idr_mesh_firewall mesh_input | ${lib.getExe pkgsLinux.gnugrep} -q 8444'";
              };
            };
          systemd.services.nscd.unitConfig.ConditionPathExists = lib.mkIf (name == "alpha") "/run/mesh-test-start-nscd";
          system.services = lib.mkMerge [
            # On beta, a TLS server with certificates of its service's own CA,
            # which a client on alpha trusts.
            (lib.mkIf (name == "beta") {
              tlsd = lib.mkMerge [
                (meshFixture.mkService {
                  id = "555555555555";
                  peers = ["666666666666"];
                  body = "tlsd";
                })
                {
                  idr.mesh.peers."666666666666".inbound.https = {
                    proto = "tcp";
                    port = 8443;
                  };
                  idr.mesh.tls = {
                    caSecret = meshFixture.secret "psk";
                    certificates.server.names = ["tls.example.test"];
                    # openssl reads its certificate once.
                    onRenew = "restart";
                  };
                  process.argv = lib.mkForce [
                    (lib.getExe pkgsLinux.openssl)
                    "s_server"
                    "-accept"
                    "[::]:8443"
                    "-cert"
                    "/run/idr-mesh/tls/server.pem"
                    # With the certificates that follow it in the file.
                    "-cert_chain"
                    "/run/idr-mesh/tls/server.pem"
                    "-key"
                    "/run/idr-mesh/tls/server.key"
                    "-www"
                  ];
                }
              ];
            })
            (lib.mkIf (name == "alpha") {
              caller = lib.mkMerge [
                (meshFixture.mkService {
                  id = "666666666666";
                  peers = ["555555555555" meshFixture.instances.beta.id];
                  body = "caller";
                })
                {
                  idr.mesh.peers."555555555555" = {
                    names = ["tls.example.test" "more.example.test"];
                    trust = ["ca"];
                  };
                }
              ];
            })
            # Root on beta shares certificates that alpha's app trusts.
            {app.idr.mesh.shared = lib.mkIf (name == "beta") ["ca" "extra-ca" "late-ca" "greeting"];}
            # beta's app opens a port to every peer by a rule of its own, and
            # has a table of its own.
            (lib.mkIf (name == "beta") {
              app.idr.mesh.firewall.input = "tcp dport 8083 accept";
              app.idr.mesh.peers = {
                ${meshFixture.instances.alpha.id}.inbound.media = media;
                "666666666666" = {
                  psk = meshFixture.secret "psk";
                  inbound.media = media;
                };
              };
              app.idr.network = {
                nftables.tables.custom.content = ''
                  chain input {
                    type filter hook input priority filter; policy accept;
                    tcp dport 8083 counter
                  }
                '';
              };
            })
            (lib.mkIf (name == "alpha") {
              # Names that only alpha's app resolves to beta's, of whose instances
              # it uses one.
              app.idr.mesh.peers.${meshFixture.instances.beta.id} = {
                names = ["named.example.test" "*.wild.example.test"];
                maxInstances = 1;
                trust = ["ca" "extra-ca"];
                shared = ["greeting"];
              };
              # This peer has no instance. A less specific live wildcard
              # must not answer for it, even while a forwarding rule matches.
              app.idr.network.dns.zones."wild.example.test".upstream = "isolated";
              app.idr.mesh.peers."999999999999" = {
                psk = meshFixture.secret "psk";
                names = ["missing.wild.example.test" "*.private.wild.example.test"];
              };
              app.systemd.service.serviceConfig = {
                IPAddressDeny = ["any"];
                IPAddressAllow = ["${meshFixture.prefix}:3333:3333:3333::/96"];
                # Marks each reload.
                ExecReload = "+${lib.getExe' pkgsLinux.coreutils "touch"} /run/mesh-test-reloaded";
              };
              app.process.argv = lib.mkForce [
                (lib.getExe pkgsLinux.busybox)
                "httpd"
                "-f"
                "-p"
                "[::]:8080"
                "-h"
                appRoot
              ];
              isolated = meshFixture.mkService {
                id = "444444444444";
                peers = [];
                body = "isolated";
              };
            })
          ];
          systemd.services.mesh-isolation-dns-probe = lib.mkIf (name == "alpha") {
            requires = ["idr-network-prepare.service"];
            after = ["idr-network-prepare.service"];
            serviceConfig = {
              ExecStart = httpd probeRoot 8080;
              NetworkNamespacePath = "/run/netns/idr-@dns";
              DynamicUser = true;
            };
          };
        })
        hosts;

      testScript =
        meshFixture.script
        + ''
          # The files of each machine's app, for its mesh and service ID.
          def files(machine):
              return f"/var/lib/idr-mesh/shared/app/{mesh_prefix.replace(':', '-')}-{instances[machine]['id']}"

          proposals = f"{files('beta')}/proposals"
          shared = f"{files('beta')}/values/{instances['beta']['id']}/ca"
          extra_ca = f"{files('beta')}/values/{instances['beta']['id']}/extra-ca"

          # Root on beta proposes a value, which etcd keeps without a lease.
          def propose(replaces, value, name="ca"):
              proposal = json.dumps({"replaces": replaces, "value": value})
              beta.succeed(
                  f"printf %s '{proposal}' | install -m 0640 -g idr-mesh /dev/stdin /var/lib/idr-mesh/drafts/{name}.json",
                  f"mv -T /var/lib/idr-mesh/drafts/{name}.json {proposals}/{name}.json",
              )

          start_all()
          alpha.wait_for_unit("idr-etcd-rbac-main.service")
          beta.succeed("systemctl start app.service")
          wait_registered(beta)
          # An actual start waits past the deployment's trust deadline.
          alpha.succeed("systemctl start --no-block app.service")
          active = "systemctl show idr-mesh-prepare@app.service --property=ActiveState --value"
          alpha.wait_until_succeeds(f"test $({active}) = activating", timeout=30)
          alpha.succeed("sleep 31")
          assert alpha.succeed(active).strip() == "activating"
          propose(None, {"certificates": []})
          propose(None, {"certificates": []}, name="extra-ca")
          alpha.wait_for_unit("app.service", timeout=60)
          wait_registered(alpha)
          # The caller trusts the CA of beta's TLS server, and starts with it.
          beta.succeed("systemctl start --no-block tlsd.service")
          alpha.succeed("systemctl start --no-block caller.service")
          alpha.succeed("systemctl start isolated.service mesh-isolation-dns-probe.service")
          alpha.wait_for_unit("isolated.service")
          alpha.wait_for_unit("caller.service", timeout=120)
          alpha.wait_for_unit("mesh-isolation-dns-probe.service")
          profiles = json.loads(alpha.succeed("cat /etc/idr-mesh/dns.json"))["services"]
          mesh_units = ["app.service", "idr-network-dns.service"]

          def mesh_pids():
              return {
                  unit: alpha.succeed(f"systemctl show {unit} --property=MainPID --value").strip()
                  for unit in mesh_units
              }

          original_pids = mesh_pids()
          dns_pid = original_pids["idr-network-dns.service"]

          def http(address, port=8080):
              return (
                  "curl --noproxy '*' --fail --silent --show-error --connect-timeout 1 --max-time 2 "
                  + f"'http://[{address}]:{port}/'"
              )

          def namespace(name, command):
              return f"ip netns exec {name} {command}"

          def blocked(machine, command):
              status, output = machine.execute(command)
              assert status == 28, f"expected a firewall timeout, got {status}: {output}"

          # Remove both layers on one end so only the opposite end can
          # enforce isolation. Pause reconciliation until we restore them.
          def remove_dns_firewalls(name):
              alpha.succeed("systemctl stop idr-networkd")
              for table in ("idr_network_dns", "idr_network"):
                  alpha.succeed(namespace(name, "nft delete table inet " + table))

          def restore_dns_firewalls():
              alpha.succeed("systemctl start idr-networkd")
              alpha.wait_until_succeeds("idr-network status | jq -e '.observed.errors == {}'", timeout=30)

          def check_nscd_isolation():
              result = json.loads(beta.succeed(inside(
                  "curl --noproxy '*' --fail --silent --max-time 5 "
                  + f"http://{instances['alpha']['id']}.mesh:8080/cgi-bin/probe",
              )))
              assert result["peerStatus"] == 0 and result["peerBody"].strip() == "beta"
              assert all(status != 0 for status in result["nscdStatus"])
              assert result["userStatus"] == 0
              for socket in ["/run/nscd/socket", "/var/run/nscd/socket"]:
                  alpha.fail(f"nsenter --target {dns_pid} --mount --net -- ${lib.getExe' pkgsLinux.netcat-openbsd "nc"} -U -z -w 1 {socket}")
              return result

          with subtest("DNS views expose only declared peers over both UDP and TCP"):
              for transport in ["", "+tcp"]:
                  query = f"dig +time=1 +tries=1 {transport}"
                  alpha.wait_until_succeeds(inside(query + f" {instances['beta']['id']}.mesh AAAA +short | grep '^fd'"))
                  for service in ["app", "isolated"]:
                      assert "status: NOERROR" in alpha.succeed(inside(query + " mesh SOA", service))
                  hidden = alpha.succeed(inside(query + f" {instances['beta']['id']}.mesh AAAA", "isolated"))
                  assert "status: NXDOMAIN" in hidden and "ANSWER: 0" in hidden
              alpha.fail(inside(http("2001:db8:1::1", 8081)))
              alpha.wait_until_succeeds(request("beta"))

          with subtest("a workload resolves the names it declares for a peer, also by wildcard"):
              beta_app = alpha.succeed(inside(f"dig +short {instances['beta']['id']}.mesh AAAA")).strip()
              for name in ["named.example.test", "any.wild.example.test"]:
                  alpha.wait_until_succeeds(inside(f"dig +time=1 +tries=1 +short {name} AAAA | grep -x '{beta_app}'"), timeout=60)
              for name in ["missing.wild.example.test", "x.private.wild.example.test"]:
                  reply = alpha.succeed(inside(f"dig +time=1 +tries=1 {name} AAAA"))
                  assert "status: SERVFAIL" in reply and "ANSWER: 0" in reply, reply
              # Only the declaring workload has them; other names stay refused.
              for machine, service, name in [
                  (alpha, "isolated", "named.example.test"),
                  (beta, "app", "named.example.test"),
                  (alpha, "app", "unclaimed.example.test"),
              ]:
                  reply = machine.succeed(inside(f"dig +time=1 +tries=1 {name} AAAA", service))
                  assert "status: REFUSED" in reply, reply

          with subtest("workloads and CoreDNS cannot change the network isolation"):
              result = check_nscd_isolation()
              process_statuses = [result["status"], alpha.succeed(f"cat /proc/{dns_pid}/status")]
              forbidden = (1 << 12) | (1 << 13) | (1 << 21)  # NET_ADMIN, NET_RAW, SYS_ADMIN
              for process_status in process_statuses:
                  status = dict(line.split(":", 1) for line in process_status.splitlines())
                  assert all(int(uid) != 0 for uid in status["Uid"].split())
                  assert int(status["CapEff"], 16) & forbidden == 0
                  assert int(status["CapBnd"], 16) & forbidden == 0
                  assert status["NoNewPrivs"].strip() == "1"
              assert result["interfaceChange"] != 0 and result["namespaceChange"] != 0

          with subtest("starting and restarting host nscd preserves running mesh DNS isolation"):
              alpha.fail("systemctl is-active --quiet nscd.service")
              alpha.succeed("test -d /run/nscd", "test ! -S /run/nscd/socket", "touch /run/mesh-test-start-nscd")
              for action in ["start", "restart", "stop", "start"]:
                  alpha.succeed(f"systemctl {action} nscd.service")
                  socket = "${lib.getExe' pkgsLinux.netcat-openbsd "nc"} -U -z -w 1 /run/nscd/socket"
                  if action == "stop":
                      alpha.fail(socket)
                  else:
                      alpha.succeed(socket)
                  check_nscd_isolation()
                  assert mesh_pids() == original_pids

          with subtest("each end of the DNS link independently rejects non-DNS connections"):
              client = profiles["isolated"]
              to_dns = namespace("idr-mesh-isolated", http(client["serverAddress"]))
              from_dns = namespace("idr-@dns", http(client["clientAddress"]) + " --local-port 53")
              assert alpha.succeed(namespace("idr-mesh-isolated", http(client["clientAddress"]))).strip() == "isolated"
              alpha.succeed("systemctl stop idr-network-dns.service")
              try:
                  remove_dns_firewalls("idr-@dns")
                  assert alpha.succeed(namespace("idr-@dns", http(client["serverAddress"]))).strip() == "reachable"
                  blocked(alpha, to_dns)
                  blocked(alpha, from_dns)
                  restore_dns_firewalls()
                  remove_dns_firewalls("idr-mesh-isolated")
                  blocked(alpha, to_dns)
                  blocked(alpha, from_dns)
              finally:
                  restore_dns_firewalls()
                  alpha.succeed("systemctl start idr-network-dns.service")
              alpha.wait_until_succeeds(request("beta"))

          with subtest("the DNS namespace cannot forward traffic between services"):
              for source, target in [("app", "isolated"), ("isolated", "app")]:
                  alpha.succeed(
                      f"ip -n idr-mesh-{source} -6 route add {profiles[target]['clientAddress']}/128 "
                      + f"via {profiles[source]['serverAddress']} dev idr-dns",
                  )
                  remove_dns_firewalls(f"idr-mesh-{source}")
              alpha.succeed(namespace("idr-@dns", "sysctl -w net.ipv6.conf.all.forwarding=1"))
              cross_service = namespace("idr-mesh-app", http(profiles["isolated"]["clientAddress"]))
              try:
                  blocked(alpha, cross_service)
                  remove_dns_firewalls("idr-@dns")
                  assert alpha.succeed(cross_service).strip() == "isolated"
              finally:
                  restore_dns_firewalls()
              blocked(alpha, cross_service)
              alpha.wait_until_succeeds(request("beta"))

          with subtest("a workload accepts from its peers only what its firewall allows"):
              beta_app = alpha.succeed(inside(f"dig +short {instances['beta']['id']}.mesh AAAA")).strip()
              for port in [8082, 8083]:
                  beta.succeed(namespace("idr-mesh-app", f"${lib.getExe pkgsLinux.busybox} httpd -p [::]:{port} -h ${probeRoot}"))

              # Refused at once, not left to time out.
              def refused(port):
                  status, output = alpha.execute(inside(http(beta_app, port)))
                  assert status == 7, f"expected a refused connection, got {status}: {output}"

              def tables():
                  return beta.succeed(namespace("idr-mesh-app", "nft list tables"))

              main = "systemctl show app.service --property=MainPID --value"
              running = beta.succeed(main)
              refused(8082)
              # The status tells of the refusal, and that the rules are the configuration's.
              beta.succeed("idr-mesh status | jq -e '.workloads.app | .firewallOutdated == false and .firewallRefused >= 1'")
              assert "idr_mesh_firewall_outdated{" in beta.succeed("idr-mesh metrics /run/mesh-test.prom && cat /run/mesh-test.prom")
              # A rule of the workload's own opens a port to every peer.
              assert alpha.succeed(inside(http(beta_app, 8083))).strip() == "reachable"
              assert "table inet custom" in tables()

              # Keep the same two sockets while the firewall goes from two UDP
              # peers to one and back. Replies never need an inbound grant.
              beta.succeed("systemd-run --unit=udp-echo ip netns exec idr-mesh-app ${lib.getExe pkgsLinux.socat} UDP6-RECVFROM:9000,fork EXEC:${pkgsLinux.coreutils}/bin/cat")
              beta.wait_until_succeeds(namespace("idr-mesh-app", "ss -lun | grep :9000"))
              for service in ("app", "caller"):
                  alpha.wait_until_succeeds(request("beta", service))
                  alpha.succeed(f"systemd-run --unit=udp-{service} ip netns exec idr-mesh-{service} ${pkgsLinux.python3}/bin/python3 ${udpClient} {beta_app} {service}")

              def datagrams(phase):
                  alpha.succeed(f"touch /run/udp-{phase}")
                  for service in ("app", "caller"):
                      expected = "refused" if phase == "withdrawn" and service == "app" else phase
                  # The first round includes loading Python in both namespaces.
                  alpha.wait_until_succeeds(f"grep -Fx {expected} /run/udp-{phase}-{service}",
                                            timeout=60 if phase == "before" else 10)

              datagrams("before")
              # Expiring the flow during the switch would mask stale access.
              flows = namespace("idr-mesh-app", "${pkgsLinux.conntrack-tools}/bin/conntrack")
              beta.succeed(flows + " -U -f ipv6 -p udp --dport 9000 -t 600")
              # A change applies to the running workload; a table that is no
              # longer declared goes.
              tls_server = "systemctl show tlsd.service --property=MainPID --value"
              restarts = "systemctl show tlsd.service --property=NRestarts --value"
              beta.wait_for_unit("tlsd.service")
              before = beta.succeed(tls_server), beta.succeed(restarts)
              beta.succeed("/run/booted-system/specialisation/firewall/bin/switch-to-configuration test", timeout=180)
              # Restarted by the deployment, once: its start found its new rules, which
              # it is ordered after.
              assert "idr-mesh-firewall-refresh.service" in beta.succeed("systemctl show tlsd.service --property=After")
              beta.wait_for_unit("tlsd.service")
              assert beta.succeed(tls_server) != before[0] and beta.succeed(restarts) == before[1]
              assert beta.succeed(flows + " -L -f ipv6 -p udp --dport 9000 2>/dev/null | grep -c dport=9000").strip() == "2"
              datagrams("withdrawn")
              beta.succeed("idr-mesh status | jq -e '.workloads.app.firewallRefused >= 1'")
              assert alpha.succeed(inside(http(beta_app, 8082))).strip() == "reachable"
              refused(8083)
              assert "table inet custom" not in tables()
              assert "table inet idr_mesh_firewall" in tables()
              beta.succeed("/run/booted-system/bin/switch-to-configuration test", timeout=180)
              datagrams("restored")
              refused(8082)
              assert alpha.succeed(inside(http(beta_app, 8083))).strip() == "reachable"
              assert beta.succeed(main) == running
              alpha.wait_until_succeeds(request("beta"))

          with subtest("a new etcd password applies without restarting the agent"):
              agent = beta.succeed("systemctl show idr-mesh-agent.service --property=InvocationID --value")
              # The RBAC host sets the new password; beta's agent reads it at its next login.
              for machine in [alpha, beta]:
                  machine.succeed("printf %s public-test-mesh-beta-rotated > /run/mesh-test-secrets/etcd-password-mesh-beta")
              alpha.succeed("systemctl restart idr-etcd-rbac-main.service")
              # Retiring the stopped workload and registering it again need logins
              # with the new password.
              beta.succeed("systemctl stop idr-mesh-netns@app.service")
              beta.wait_until_fails("test -e /run/idr-mesh-agent/registered/app", timeout=60)
              beta.succeed("systemctl start app.service")
              wait_registered(beta)
              assert beta.succeed("systemctl show idr-mesh-agent.service --property=InvocationID --value") == agent
              alpha.wait_until_succeeds(request("beta"))

          with subtest("a workload uses at most the declared number of a peer's instances"):
              beta_id = instances["beta"]["id"]
              real = alpha.succeed("jq -r '.state.peers[0].instanceId' /run/idr-mesh-apply/app/desired.json").strip()
              # A second instance of beta's service, as a flood would register.
              fake_key = alpha.succeed("wg genkey | wg pubkey").strip()
              registration = json.dumps({
                  "publicKey": fake_key,
                  "publicAddresses": [f"192.0.2.{n}" for n in range(1, 9)],
                  "peers": {},
                  "port": 31000,
                  "healthPort": 30999,
              })
              lease = registration_lease(beta)
              alpha.succeed(admin + f"put --lease={lease} {scope}{beta_id}/instances/0badcafe '{registration}'")
              alpha.wait_until_succeeds(
                  "test $(jq '.state.peers | length' /run/idr-mesh-agent/peers/app.json) = 2", timeout=60
              )
              def app_with_capacity():
                  # Discovery can advance again between a wait and a separate status read.
                  return json.loads(alpha.wait_until_succeeds(
                      "idr-mesh status | jq -ce '.workloads.app | select(.peerCapacity != null)'", timeout=60
                  ))

              status = app_with_capacity()
              used = json.loads(alpha.succeed("jq -c '[.state.peers[].instanceId]' /run/idr-mesh-apply/app/desired.json"))
              assert used == [real], used
              assert status["ignoredInstances"] == 1, status
              assert status["peerCapacity"][beta_id] == {"discovered": 2, "limit": 1, "excluded": 1}, status
              alpha.wait_until_succeeds(request("beta"))
              # An unrelated registration that lists no peers cannot
              # displace a mutual peer even while its program is stopped.
              beta.succeed("systemctl stop app.service")
              alpha.wait_until_succeeds(
                  f"jq -e '.state.peers[] | select(.instanceId == \"{real}\") | .readiness.state == \"unready\"' /run/idr-mesh-agent/peers/app.json"
              )
              wait_mesh_idle(alpha)
              assert alpha.succeed("jq -r '.state.peers[0].instanceId' /run/idr-mesh-apply/app/desired.json").strip() == real
              beta.succeed("systemctl start app.service")
              alpha.wait_until_succeeds(request("beta"))
              # Discovery keeps an instance whose registration is gone, as of a
              # lost machine; the limit excludes none of those that run.
              alpha.succeed(admin + f"lease revoke {lease}")
              alpha.wait_until_succeeds(
                  f"jq -e '.state.peers[] | select(.publicKey == \"{fake_key}\") | .registrationPresent == false' /run/idr-mesh-agent/peers/app.json",
                  timeout=60,
              )
              status = app_with_capacity()
              assert status["peerCapacity"][beta_id] == {"discovered": 1, "limit": 1, "excluded": 0}, status
              lease = registration_lease(beta)
              # A draining replica may keep its tunnel above the limit.
              checked = json.dumps(dict(json.loads(registration), healthChecked=True))
              draining = json.dumps(dict(version=1, publicKey=fake_key, invocation="0" * 32, state="draining", checks={}))
              alpha.succeed(admin + f"put --lease={lease} {scope}{beta_id}/instances/0badcafe '{checked}'",
                            admin + f"put --lease={lease} {scope}{beta_id}/health/0badcafe '{draining}'")
              alpha.wait_until_succeeds("jq -e '.state.peers | length == 2' /run/idr-mesh-apply/app/desired.json")
              wait_mesh_idle(alpha)
              metrics = alpha.succeed("idr-mesh metrics /run/mesh-test.prom && cat /run/mesh-test.prom")
              labels = f'workload="app",service="{instances["alpha"]["id"]}",peer="{beta_id}"'
              assert f'idr_mesh_peer_instances_excluded{{{labels}}} 0' in metrics, metrics
              assert f'idr_mesh_peer_instance_limit{{{labels}}} 1' in metrics, metrics
              alpha.succeed(admin + f"lease revoke {lease}")
              alpha.wait_until_succeeds(request("beta"))

          with subtest("a workload trusts the certificates that a peer shares, updated in place"):
              app = alpha.succeed("systemctl show app.service --property=MainPID --value").strip()
              environment = alpha.succeed(f"tr '\\0' '\\n' < /proc/{app}/environ").split()
              assert "SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt" in environment, environment
              system = alpha.succeed("cat /etc/ssl/certs/ca-certificates.crt")
              same_as_system = f"cmp <(nsenter --target {app} --mount cat /etc/ssl/certs/ca-certificates.crt) /etc/ssl/certs/ca-certificates.crt"
              alpha.succeed(same_as_system)
              # Neither value has a certificate yet.
              missing = "idr-mesh status | jq -e '.workloads.app.missingTrust == "
              beta_id = instances["beta"]["id"]
              alpha.succeed(missing + f"[\"{beta_id}/ca\",\"{beta_id}/extra-ca\"]'")
              metrics = alpha.succeed("idr-mesh metrics /run/mesh-test.prom && cat /run/mesh-test.prom")
              assert f'idr_mesh_missing_trust{{workload="app",service="{instances["alpha"]["id"]}"}} 2' in metrics, metrics
              certificate = beta.succeed("cat ${../../etcd/checks/fixtures/ca.pem}").strip()
              initial = json.loads(beta.succeed(f"cat {shared}.json"))
              propose(initial["revision"], {"certificates": [certificate]})
              beta.wait_until_succeeds(f"test $(jq '.value.certificates | length' {shared}.json) = 1", timeout=60)
              first = json.loads(beta.succeed(f"cat {shared}.json"))
              # The agent removes each proposal once etcd has answered.
              beta.wait_until_succeeds(f"test -z \"$(ls -A {proposals}/)\"", timeout=30)
              assert first["value"]["certificates"] == [certificate], first
              stored = json.loads(alpha.succeed(admin + f"get {scope}{instances['beta']['id']}/shared/ca --write-out=json"))
              assert "lease" not in stored["kvs"][0], stored
              # The test's CA is also among the system's certificates.
              def delivered(path):
                  bundle = alpha.succeed(f"nsenter --target {app} --mount cat {path}")
                  return bundle.startswith(system) and bundle[len(system):].strip() == certificate

              retry(lambda _: delivered("/etc/ssl/certs/ca-certificates.crt"), timeout_seconds=60)
              for path in ["/etc/ssl/certs/ca-certificates.crt", "/etc/pki/tls/certs/ca-bundle.crt"]:
                  assert delivered(path), path
              alpha.wait_until_succeeds(missing + f"[\"{beta_id}/extra-ca\"]'", timeout=30)

              # A proposal for a value that has since changed is not stored.
              propose(None, {"certificates": []})
              beta.wait_until_succeeds("journalctl -u idr-mesh-agent.service --grep 'outdated proposal for ca'", timeout=60)
              assert json.loads(beta.succeed(f"cat {shared}.json")) == first

              propose(first["revision"], {"certificates": []})
              beta.wait_until_succeeds(f"test $(jq '.value.certificates | length' {shared}.json) = 0", timeout=60)
              alpha.wait_until_succeeds(same_as_system, timeout=60)
              assert alpha.succeed("systemctl show app.service --property=MainPID --value").strip() == app

              # A separate trusted value reaches the HTTPS bundle. The
              # service's SPIFFE authority comes only from its ca value.
              record = "/run/idr-mesh-apply/app/shared.json"
              extra = json.loads(beta.succeed(f"cat {extra_ca}.json"))
              propose(extra["revision"], {"certificates": [certificate]}, name="extra-ca")
              alpha.wait_until_succeeds(f"jq -e '.state.recordTrusted | any(.trustedName == \"extra-ca\" and (.trustedCertificates | length) == 1)' {record}", timeout=60)
              assert delivered("/etc/ssl/certs/ca-certificates.crt")
              alpha.succeed(f"nsenter --target {app} --mount jq -e '.trust_domains == {{}}' /run/idr-mesh/trust/spiffe.json")
              extra = json.loads(beta.succeed(f"cat {extra_ca}.json"))
              propose(extra["revision"], {"certificates": []}, name="extra-ca")
              alpha.wait_until_succeeds(same_as_system, timeout=60)

              # Certificates of a value that the workload no longer trusts, as
              # after it was removed from its configuration while the workload
              # was stopped, are gone when it starts.
              fixture = "${../../etcd/checks/fixtures/ca.pem}"
              alpha.succeed(
                  "systemctl stop app.service",
                  f"jq -c --rawfile pem {fixture} '.state.recordTrusted += [{{trustedOwner: \"333333333333\", trustedName: \"removed\", trustedCertificates: [$pem]}}]' {record} > /run/shared.json",
                  f"mv /run/shared.json {record}",
                  f"cat /etc/ssl/certs/ca-certificates.crt {fixture} > {files('alpha')}/certs/ca-certificates.crt",
                  "systemctl start app.service",
              )
              app = alpha.succeed("systemctl show app.service --property=MainPID --value").strip()
              alpha.succeed(f"cmp <(nsenter --target {app} --mount cat /etc/ssl/certs/ca-certificates.crt) /etc/ssl/certs/ca-certificates.crt")

          with subtest("a missing new CA delays a reload only briefly and reaches the running workload later"):
              probe = "systemctl show mesh-isolation-host-probe.service -P InvocationID"
              old_probe = alpha.succeed(probe)
              alpha.succeed("rm -f /run/mesh-test-reloaded")
              alpha.succeed("/run/booted-system/specialisation/trust/bin/switch-to-configuration test", timeout=60)
              alpha.succeed("test -e /run/mesh-test-reloaded", "systemctl is-active mesh-isolation-host-probe.service")
              assert alpha.succeed(probe) != old_probe
              timing = "systemctl show idr-mesh-trust-configured.service -P "
              waited = int(alpha.succeed(timing + "ExecMainExitTimestampMonotonic")) - int(alpha.succeed(timing + "ExecMainStartTimestampMonotonic"))
              assert 20_000_000 < waited < 31_000_000, waited
              pem = f"/run/idr-mesh/trust/{beta_id}/late-ca.pem"
              alpha.succeed(f"nsenter --target {app} --mount test ! -e {pem}", "rm /run/mesh-test-reloaded")
              propose(None, {"certificates": [certificate]}, name="late-ca")
              alpha.wait_until_succeeds("test -e /run/mesh-test-reloaded", timeout=30)
              assert alpha.succeed(f"nsenter --target {app} --mount cat {pem}").strip() == certificate
              assert delivered("/etc/ssl/certs/ca-certificates.crt")

          with subtest("workloads read the values of their service and of the peers they read"):
              beta_id = instances["beta"]["id"]
              app = alpha.succeed("systemctl show app.service --property=MainPID --value").strip()
              alpha.succeed("jq -e .services.app.reload /etc/idr-mesh/services.json", "rm -f /run/mesh-test-reloaded")
              propose(None, "hello", name="greeting")
              greeting = f"/run/idr-mesh/shared/{beta_id}/greeting.json"

              def read(machine, path):
                  # As an unprivileged user inside the workload.
                  return machine.succeed(inside(f"setpriv --reuid 65534 --regid 65534 --clear-groups cat {path}").replace("--net -- ", "-- "))

              for machine in [alpha, beta]:
                  machine.wait_until_succeeds(inside(f"test -e {greeting}").replace("--net -- ", "-- "), timeout=60)
                  assert json.loads(read(machine, greeting))["value"] == "hello"
              # The caller reads ca through its PEM trust bundle.
              alpha.fail(inside(f"test -e /run/idr-mesh/shared/{beta_id}/ca.json").replace("--net -- ", "-- "))
              beta.succeed(inside(f"test -e /run/idr-mesh/shared/{beta_id}/ca.json").replace("--net -- ", "-- "))
              # alpha's app, which can reload, reloads for the new value.
              alpha.wait_until_succeeds("test -e /run/mesh-test-reloaded", timeout=30)
              assert alpha.succeed("systemctl show app.service --property=MainPID --value").strip() == app

              # A change while the workload starts reloads it once it runs.
              stored = f"{files('alpha')}/values/{beta_id}/greeting.json"
              revision = json.loads(alpha.succeed(f"cat {stored}"))["revision"]
              # The start goes on once /run/mesh-test-continue exists.
              alpha.succeed(
                  "rm -f /run/mesh-test-continue",
                  "mkdir -p /run/systemd/system/app.service.d",
                  "printf '[Service]\\nExecStartPre=${lib.getExe pkgsLinux.bash} -c \"until [ -e /run/mesh-test-continue ]; do ${lib.getExe' pkgsLinux.coreutils "sleep"} 0.2; done\"\\n' > /run/systemd/system/app.service.d/slow.conf",
                  "systemctl daemon-reload",
                  "systemctl restart --no-block app.service",
              )
              state = "systemctl show app.service --property=ActiveState --value"
              alpha.wait_until_succeeds(f"test $({state}) = activating", timeout=10)
              alpha.succeed("rm -f /run/mesh-test-reloaded")
              propose(revision, "hello again", name="greeting")
              alpha.wait_until_succeeds(f"grep -q 'hello again' {stored}", timeout=30)
              assert alpha.succeed(state).strip() == "activating"
              alpha.succeed("touch /run/mesh-test-continue")
              alpha.wait_for_unit("app.service")
              alpha.wait_until_succeeds("test -e /run/mesh-test-reloaded", timeout=30)
              alpha.succeed("rm -r /run/systemd/system/app.service.d", "systemctl daemon-reload")

          with subtest("a proposal that etcd keeps rejecting shows as pending"):
              pending = "idr-mesh status | ${lib.getExe pkgsLinux.jq} -e '.workloads.app.pendingProposals == "
              beta.wait_until_succeeds(pending + "[]'", timeout=30)
              # Larger than etcd's request limit.
              beta.succeed(
                  "head -c 2000000 /dev/zero | tr '\\0' a | ${lib.getExe pkgsLinux.jq} -Rc '{replaces: null, value: .}' | install -m 0640 -g idr-mesh /dev/stdin /var/lib/idr-mesh/drafts/greeting.json",
                  f"mv -T /var/lib/idr-mesh/drafts/greeting.json {proposals}/greeting.json",
              )
              beta.wait_until_succeeds("journalctl -u idr-mesh-agent.service --grep 'could not store the proposal for greeting'", timeout=60)
              beta.succeed(pending + "[\"greeting\"]'")
              metrics = beta.succeed("idr-mesh metrics /run/mesh-test.prom && cat /run/mesh-test.prom")
              assert f'idr_mesh_pending_proposals{{workload="app",service="{instances["beta"]["id"]}"}} 1' in metrics, metrics
              beta.succeed(f"rm {proposals}/greeting.taken")
              beta.wait_until_succeeds(pending + "[]'", timeout=30)

          with subtest("a failed reload shows until a reload succeeds"):
              failed = "idr-mesh status | jq -e '.workloads.app.reloadFailed == "
              alpha.succeed(failed + "false'")
              alpha.succeed(
                  "mkdir -p /run/systemd/system/app.service.d",
                  "printf '[Service]\\nExecReload=\\nExecReload=${lib.getExe' pkgsLinux.coreutils "false"}\\n' > /run/systemd/system/app.service.d/fail.conf",
                  "systemctl daemon-reload",
              )
              alpha.fail("systemctl reload app.service")
              alpha.succeed(failed + "true'")
              metrics = alpha.succeed("idr-mesh metrics /run/mesh-test.prom && cat /run/mesh-test.prom")
              assert f'idr_mesh_reload_failed{{workload="app",service="{instances["alpha"]["id"]}"}} 1' in metrics, metrics
              alpha.succeed("rm -r /run/systemd/system/app.service.d", "systemctl daemon-reload", "systemctl reload app.service")
              alpha.succeed(failed + "false'")

          with subtest("a crashed workload shows as inactive until systemd restarts it, and its restarts count"):
              state = "idr-mesh status | jq -e '.workloads.app | .active == {} and .restarts == {}'"
              alpha.succeed(state.format("true", 0))
              alpha.succeed("systemctl kill --signal=SIGKILL app.service")
              # systemd waits five seconds before it restarts a service.
              alpha.wait_until_succeeds(state.format("false", 0), timeout=10)
              alpha.wait_until_succeeds(state.format("true", 1), timeout=30)
              metrics = alpha.succeed("idr-mesh metrics /run/mesh-test.prom && cat /run/mesh-test.prom")
              assert f'idr_mesh_workload_restarts_total{{workload="app",service="{instances["alpha"]["id"]}"}} 1' in metrics, metrics

          with subtest("a service issues certificates with a CA of its own, which a peer trusts"):
              beta.wait_for_unit("tlsd.service")
              alpha.wait_for_unit("caller.service")
              wait_registered(beta, "tlsd")
              wait_registered(alpha, "caller")
              fetch = inside("curl --noproxy '*' --fail --silent --show-error --connect-timeout 2 --max-time 4 https://{}:8443/", "caller")
              # With the caller's own bundle, which has the server's CA.
              alpha.wait_until_succeeds(fetch.format("tls.example.test") + " | grep -F 's_server'", timeout=90)
              # The certificate is for no other name of the server.
              alpha.fail(fetch.format("555555555555.mesh"))
              # The CA alone, for a program that trusts this peer only.
              alone = inside("curl --noproxy '*' --fail --silent --connect-timeout 2 --max-time 4 --cacert /run/idr-mesh/trust/555555555555/ca.pem https://{}:8443/", "caller")
              alpha.succeed(alone.format("tls.example.test"))

              issued = "/var/lib/idr-mesh/tls/issued/tlsd"
              # The workload's group reads the key, as the serving workload does, and
              # nobody else.
              assert beta.succeed(f"stat -c '%a %G' {issued}/server.key").strip() == "640 idr-mesh-tls-tlsd"
              beta.fail(f"setpriv --reuid 65534 --regid 65534 --clear-groups cat {issued}/server.key")

              # The CA may sign for the certificates' names only.
              value = f"/var/lib/idr-mesh/shared/tlsd/{mesh_prefix.replace(':', '-')}-555555555555/values/555555555555/ca.json"
              limits = beta.succeed(f"jq -r '.value.certificates[0]' {value} | openssl x509 -noout -ext nameConstraints")
              assert "DNS:tls.example.test" in limits and "IP:0.0.0.0/0.0.0.0" in limits, limits
              assert json.loads(beta.succeed(f"jq -c .value.limits {value}")) == [["tls.example.test"]]

              tlsd = beta.succeed(tls_server).strip()
              # A second preparation can run between the first one and
              # the application's check of its startup prerequisites.
              for step, result in [("tls", "tls"), ("prepare", "prepared")]:
                  unit = f"idr-mesh-{step}@tlsd.service"
                  override = f"/run/systemd/system/{unit}.d"
                  marker = f"/run/idr-mesh-steps/tlsd/{result}"
                  refreshing = "/run/idr-mesh-steps/tlsd/refreshing"
                  readonly = "ExecStartPre=${pkgsLinux.coreutils}/bin/test ! -w /run\\n" if step == "prepare" else ""
                  beta.succeed(
                      f"mkdir -p {override}",
                      f"printf '[Service]\\n{readonly}ExecStartPre=${pkgsLinux.coreutils}/bin/touch {refreshing}\\n"
                      "ExecStartPre=${pkgsLinux.coreutils}/bin/sleep 3\\nExecStartPre=${pkgsLinux.coreutils}/bin/false\\n'"
                      f" > {override}/delay.conf",
                      "systemctl daemon-reload",
                      f"systemctl start --no-block {unit}",
                  )
                  beta.wait_until_succeeds(f"test -e {refreshing}", timeout=15)
                  beta.succeed(f"test -r {marker}")
                  beta.wait_until_succeeds(f"systemctl is-failed {unit}", timeout=15)
                  beta.fail(f"test -e {marker}")
                  alpha.succeed(fetch.format("tls.example.test"))
                  beta.succeed(f"rm {override}/delay.conf {refreshing}", "systemctl daemon-reload",
                               f"systemctl start {unit}", f"test -r {marker}")
              # A run within a day of the last one issues nothing, and the
              # workload goes on.
              assert beta.succeed(tls_server).strip() == tlsd
              served = "openssl s_client -connect [::1]:8443 </dev/null 2>/dev/null | openssl x509 -noout -fingerprint"
              first_served = beta.succeed(inside(served, "tlsd"))
              # Without the certificate on record, as a day later, it issues
              # another, and the workload restarts to serve it.
              beta.succeed(
                  f"rm /var/lib/idr-mesh-ca/tls/tlsd/{mesh_prefix.replace(':', '-')}-555555555555/leaves/server.json",
                  "systemctl start idr-mesh-tls@tlsd.service",
              )
              beta.wait_until_succeeds(f"test \"$({tls_server})\" != {tlsd}", timeout=30)
              beta.wait_until_succeeds(inside(served, "tlsd") + f" | grep -vF '{first_served.strip()}'", timeout=30)
              alpha.wait_until_succeeds(fetch.format("tls.example.test"), timeout=30)

          pods = {"first": "c" * 64, "second": "d" * 64}

          def trust_file(pod):
              return f"/run/idr-mesh-attachments/trust/{pods[pod]}.json"

          def granted(pod):
              return json.loads(alpha.succeed(f"cat {trust_file(pod)}"))["state"]

          # As an application that reads its bundle once: it keeps its copy
          # until the caller has it load another.
          def load(pod, copy):
              state = granted(pod)
              alpha.succeed(f"cp {state['directory']}/certs/ca-certificates.crt /run/{copy}.crt")
              return state["generation"]

          def adopt(pod, generation):
              return f"idr-mesh ctl adopt {pods[pod]} {generation}"

          def from_pod(pod, copy, name):
              view = json.loads(alpha.succeed(f"cat /run/idr-mesh-attachments/views/{pods[pod]}.json"))["state"]
              address = next(peer["address"] for peer in view["peers"] if peer["service"] == "555555555555")
              return (f"ip netns exec {pod} curl --noproxy '*' --fail --silent --show-error --connect-timeout 2 --max-time 4 "
                      f"--cacert /run/{copy}.crt --resolve {name}:8443:[{address}] https://{name}:8443/")

          def standing(kind, count):
              beta.wait_until_succeeds(f"idr-mesh status | jq -e '(.workloads.tlsd.{kind}.ca | length) == {count}'", timeout=60)

          with subtest("attached instances of the same service share the certificates that their template grants"):
              for pod, key in pods.items():
                  alpha.succeed(f"ip netns add {pod}", f"ip -n {pod} link set lo up", f"idr-mesh ctl attach pod {key} /run/netns/{pod}")
                  alpha.wait_until_succeeds(f"jq -e '.state | .missing == [] and (.certificates[\"555555555555/ca\"] | length) == 1' {trust_file(pod)}", timeout=60)
                  alpha.wait_until_succeeds(f"jq -e 'any(.state.peers[]; .service == \"555555555555\")' /run/idr-mesh-attachments/views/{key}.json", timeout=60)
              directory = granted("first")["directory"]
              assert granted("second")["directory"] == directory
              alpha.succeed(
                  f"cmp {directory}/trust/555555555555/ca.pem <(" + inside("cat /run/idr-mesh/trust/555555555555/ca.pem", "caller") + ")",
                  f"cmp {directory}/trust/spiffe.json <(" + inside("cat /run/idr-mesh/trust/spiffe.json", "caller") + ")",
                  f"cmp {directory}/certs/ca-certificates.crt <(" + inside("cat /etc/ssl/certs/ca-certificates.crt", "caller") + ")",
                  f"test $(find {directory} -type f | wc -l) = 3",
                  f"! grep -r 'PRIVATE KEY' {directory}",
              )
              alpha.fail(f"setpriv --reuid 65534 --regid 65534 --clear-groups ls {directory}")
              # Nothing counts as trusted before the caller says so.
              standing("unlisted", 2)
              initial = {pod: load(pod, f"{pod}-initial") for pod in pods}
              alpha.fail(adopt("first", initial["second"]))
              for pod in pods:
                  alpha.succeed(adopt(pod, initial[pod]))
                  assert granted(pod)["adopted"]
                  alpha.wait_until_succeeds(from_pod(pod, f"{pod}-initial", "tls.example.test"), timeout=60)
              standing("holdouts", 0)

          with subtest("a name added to a certificate is served once the peers rely on a CA that may sign for it"):
              more = fetch.format("more.example.test")
              alpha.fail(more)
              beta.succeed(f"jq -r '.value.certificates[0]' {value} > /run/mesh-test-first-ca.pem")
              beta.succeed("/run/current-system/specialisation/named/bin/switch-to-configuration test", timeout=180)
              # A new CA for both names, cross-signed by the one before it.
              beta.wait_until_succeeds(f"jq -e '(.value.certificates | length) == 2 and (.value.limits[0] | length) == 2' {value}", timeout=90)
              # The caller, which read its trust at its start, relies on the
              # older CA: the name it knew goes on working, and the certificate
              # has no other.
              # So do the attached instances, which have not loaded the newer one.
              standing("holdouts", 3)
              # The certificate is the new CA's, and one that trusts only the CA
              # before it follows the chain in the certificate's file to that one.
              beta.wait_until_succeeds(
                  f"jq -r '.value.certificates[0]' {value} > /run/mesh-test-second-ca.pem && "
                  f"openssl verify -CAfile /run/mesh-test-second-ca.pem {issued}/server.pem && "
                  f"openssl verify -CAfile /run/mesh-test-first-ca.pem -untrusted {issued}/server.pem {issued}/server.pem",
                  timeout=60,
              )
              beta.fail(f"openssl verify -CAfile /run/mesh-test-first-ca.pem {issued}/server.pem")
              # As does a client of the running server that trusts that CA alone.
              beta.wait_until_succeeds(
                  "set -o pipefail; nsenter --target \"$(systemctl show tlsd.service --property=MainPID --value)\" --net -- "
                  "openssl s_client -connect [::1]:8443 -servername tls.example.test -verify_hostname tls.example.test "
                  "-CAfile /run/mesh-test-first-ca.pem -verify_return_error </dev/null 2>/dev/null "
                  # And it is the certificate in the file that the server presents.
                  f"| openssl x509 -noout -fingerprint | grep -Fx \"$(openssl x509 -noout -fingerprint -in {issued}/server.pem)\"",
                  timeout=60,
              )
              alpha.wait_until_succeeds(fetch.format("tls.example.test"), timeout=60)
              alpha.fail(more)
              # Once it has started again, every instance relies on the new CA,
              # the older one goes, and the certificate has both names.
              alpha.succeed("systemctl restart caller.service")
              wait_registered(alpha, "caller")
              standing("holdouts", 2)
              for pod in pods:
                  alpha.wait_until_succeeds(f"jq -e '.state | (.adopted | not) and (.certificates[\"555555555555/ca\"] | length) == 2' {trust_file(pod)}", timeout=60)
                  alpha.succeed(from_pod(pod, f"{pod}-initial", "tls.example.test"))
                  # What it loaded before is not what it must load now.
                  alpha.fail(adopt(pod, initial[pod]))
              both = load("first", "first-both")
              alpha.succeed(adopt("first", both))
              standing("holdouts", 1)
              # The report outlives the programs that keep it, and a run of
              # the issuer leaves the older CA to the second instance.
              alpha.succeed("systemctl restart idr-mesh-netd.service idr-mesh-agent.service")
              wait_registered(alpha, f"idr-attached-{pods['first']}-pod")
              wait_registered(alpha, f"idr-attached-{pods['second']}-pod")
              assert granted("first")["adopted"] and granted("first")["generation"] == both
              assert not granted("second")["adopted"]
              beta.succeed("systemctl start idr-mesh-tls@tlsd.service", f"jq -e '(.value.certificates | length) == 2' {value}")
              standing("holdouts", 1)
              alpha.succeed(from_pod("second", "second-initial", "tls.example.test"))
              # One that is gone holds nothing back.
              alpha.succeed(f"idr-mesh ctl detach {pods['second']}", f"test ! -e {trust_file('second')}")
              beta.wait_until_succeeds(f"jq -e '(.value.certificates | length) == 1' {value}", timeout=120)
              # The server restarts with the new certificate. The two names
              # can have different cached answers while it registers again.
              alpha.wait_until_succeeds(more + " && " + fetch.format("tls.example.test"), timeout=90)
              # The first instance went from one CA to the other without a gap. It
              # trusts all that is left, so it need not load anything again. What
              # both loaded at first is of no use any more.
              alpha.wait_until_succeeds(from_pod("first", "first-both", "more.example.test"), timeout=30)
              alpha.succeed(from_pod("first", "first-initial", "more.example.test") + " && false || test $? -eq 60")
              alpha.wait_until_succeeds(f"jq -e '.state | .adopted and .confirmed == .certificates and (.certificates[\"555555555555/ca\"] | length) == 1' {trust_file('first')}", timeout=60)
              assert load("first", "first-last") == both
              alpha.succeed(from_pod("first", "first-last", "more.example.test"))
              standing("holdouts", 0)
              # The agent's next full pass removes what no instance uses.
              alpha.succeed("systemctl reload idr-mesh-agent.service")
              alpha.wait_until_succeeds(f"test \"/var/lib/idr-mesh/bundles/$(ls /var/lib/idr-mesh/bundles)\" = {granted('first')['directory']}", timeout=30)

          with subtest("a running instance follows a withdrawn grant and a changed port range"):
              def unchanged():
                  return alpha.succeed(
                      "systemctl show --property=InvocationID --value caller.service idr-mesh-netns@caller.service isolated.service",
                      "ip netns exec first wg show idr-mesh public-key",
                  )
              before = unchanged()
              last = granted("first")
              alpha.succeed("/run/booted-system/specialisation/untrusted/bin/switch-to-configuration test", timeout=180)
              alpha.succeed(f"test ! -e {trust_file('first')}")
              alpha.fail(adopt("first", last["generation"]))
              assert unchanged() == before
              alpha.wait_until_succeeds("port=$(ip netns exec first wg show idr-mesh listen-port); test $port -gt 40000 -a $port -le 40099", timeout=60)
              # It still reaches the server: only the certificates are gone.
              alpha.succeed(from_pod("first", "first-last", "more.example.test"), more)
              standing("unlisted", 0)
              alpha.succeed("/run/booted-system/bin/switch-to-configuration test", timeout=180)
              alpha.wait_until_succeeds(f"jq -e '.state | .missing == [] and .directory == \"{last['directory']}\" and (.adopted | not)' {trust_file('first')}", timeout=60)
              assert unchanged() == before
              # The same files again still need the caller's word, and a late one
              # from before the withdrawal is none.
              standing("unlisted", 1)
              alpha.fail(adopt("first", last["generation"]))
              alpha.succeed(adopt("first", load("first", "first-last")))
              standing("unlisted", 0)

          with subtest("either side can change a mesh password first"):
              unit = "systemctl show idr-mesh-agent -p InvocationID --value"
              original = alpha.succeed(unit)
              settings = alpha.succeed("systemctl show idr-mesh-agent -p ExecStart --value | grep -o '/nix/store/[^ ]*-idr-mesh-etcd.json' | head -1").strip()
              login = json.loads(alpha.succeed(f"cat {settings}"))[0]
              current = login["passwordFile"]
              alternate, previous = login["alternate"]
              assert alternate == "mesh-alpha.idr-previous"

              def registered_again():
                  alpha.succeed("systemctl stop idr-mesh-netns@app.service")
                  alpha.wait_until_fails("test -e /run/idr-mesh-agent/registered/app", timeout=60)
                  alpha.succeed("systemctl start app.service")
                  wait_registered(alpha)
                  assert alpha.succeed(unit) == original
                  beta.wait_until_succeeds(request("alpha"))

              # A different current password each time prevents session reuse.
              alpha.succeed(f"cmp {current} {previous}", f"printf %s public-test-new > {current}")
              alpha.fail(f"cmp {current} {previous}")
              registered_again()
              alpha.succeed("printf %s public-test-new | " + admin + "user passwd --interactive=false mesh-alpha",
                            f"cat {previous} > {current}")
              alpha.fail(etcd + "--user=mesh-alpha:public-test-mesh-alpha user get mesh-alpha")
              registered_again()
              alpha.succeed("systemctl restart idr-etcd-rbac-main")
        '';
    });
  };
}
