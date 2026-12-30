top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.pdns-recursor = pkgs.testers.runNixOSTest ({
      meshFixture,
      nodes,
      ...
    }: let
      inherit (pkgs.pkgsLinux) openssl pdns pdns-recursor;
      id = "d05000000002";
      gatewayId = "d05000000003";
      psk.exec = "printf %s ${meshFixture.psk}";
      client = nodes.alpha.system.services.app.idr.pdns-recursor-client.checkout;
      certificates = ../../envoy/checks/fixtures;
      dig = lib.getExe' pkgs.pkgsLinux.dig "dig";
      # Each authority signs its own copy of the zone with a fresh key in the VM.
      directory = n:
        pkgs.writeTextDir "pdns.conf" ''
          launch=gsqlite3
          gsqlite3-database=/run/source${n}/zones
          gsqlite3-dnssec=yes
          socket-dir=/run/source${n}
          local-address=::
          local-port=530${n}
          security-poll-suffix=
        '';
      source = n: let
        util = "${pdns}/bin/pdnsutil --config-dir=${directory n}";
        zone = pkgs.writeText "corp.test" ''
          $ORIGIN corp.test.
          $TTL 600
          @ IN SOA ns.corp.test. hostmaster.corp.test. 1 60 30 3600 600
          @ IN NS ns
          ns IN AAAA ::1
          api IN A 192.0.2.${n}
          fresh IN A 192.0.2.${n}
        '';
      in {
        idr.network.join = "authority";
        process.argv = ["${pdns}/bin/pdns_server" "--config-dir=${directory n}" "--daemon=no" "--guardian=no"];
        systemd.service.serviceConfig = {
          DynamicUser = true;
          RuntimeDirectory = "source${n}";
          ExecStartPre = [
            ''${lib.getExe' pkgs.pkgsLinux.sqlite "sqlite3"} /run/source${n}/zones ".read ${pdns}/share/doc/pdns/schema.sqlite3.sql"''
            "${util} zone load corp.test ${zone}"
            "${util} zone secure corp.test"
          ];
        };
      };
      forward = host: port: [
        {
          zone = "corp.test.";
          forwarders = ["[${host}]:${toString port}"];
        }
      ];
    in {
      name = "pdns-recursor";
      imports = [(lib.modules.importApply ../../mesh/checks/fixture.nix {inherit top;})];

      defaults = {config, ...}: {
        imports = [(lib.modules.importApply ../../telemetry/checks/collector.nix {inherit top;})];
        idr.network.namespaces.authority.links.resolver.inbound = lib.genAttrs ["udp" "tcp"] (proto: {
          inherit proto;
          port = {
            from = 5301;
            to = 5302;
          };
        });
        system.services.source1 = source "1";
        system.services.resolver = {
          imports = [top.self.modules.service.pdns-recursor];
          idr.mesh = {
            inherit id;
            rolling.enable = true;
            peers.${meshFixture.instances.beta.id} = {inherit psk;};
          };
          idr.pdns-recursor = {
            clients.checkout = {
              meshId = meshFixture.instances.alpha.id;
              inherit psk;
            };
            clients.edge = {
              meshId = gatewayId;
              inherit psk;
            };
            settings.recursor = {
              hint_file = "no";
              forward_zones = forward config.idr.network.addresses.authority.ipv6 5301;
            };
          };
        };
      };

      nodes.alpha = {config, ...}: {
        system.services = {
          app = {
            imports = [nodes.beta.system.services.resolver.idr.pdns-recursor.clients.checkout.module];
            idr.pdns-recursor-client.checkout.forward = ["corp.test"];
          };
          source2 = source "2";
          # Start with only beta, then finish with only alpha.
          resolver.systemd.service.wantedBy = lib.mkOverride 900 [];
          gateway = {config, ...}: let
            sources = ["192.168.1.2/32"];
            bind = protocol: port: {
              inherit protocol;
              listen_address = "0.0.0.0:${toString port}";
              tls.certificates = [
                {
                  certificate = config.idr.secrets.tls;
                  key = config.idr.secrets.tls;
                }
              ];
            };
          in {
            imports = [
              top.self.modules.service.dnsdist
              nodes.beta.system.services.resolver.idr.pdns-recursor.clients.edge.module
            ];
            idr.secrets.tls = {
              sopsFile = certificates + "/vault-first.enc.json";
              key = "tls-vault_cert_pem";
            };
            idr.network.links.physical.publish = {
              dot = {
                inherit sources;
                proto = "tcp";
                port = 853;
                targetPort = 8853;
              };
              doh = {
                inherit sources;
                proto = "tcp";
                port = 443;
                targetPort = 8443;
              };
            };
            idr.pdns-recursor-client.edge.forward = ["."];
            idr.dnsdist.settings = {
              acl = sources;
              binds = [(bind "DoT" 8853) (bind "DoH" 8443)];
              backends = [
                {
                  protocol = "Do53";
                  address = "${config.idr.pdns-recursor-client.edge.listen}:53";
                  health_checks.qname = "ns.corp.test.";
                }
              ];
            };
          };
        };
        specialisation.updated.configuration.system.services.resolver.idr.pdns-recursor.settings.recursor.forward_zones =
          lib.mkForce (forward config.idr.network.addresses.authority.ipv6 5302);
        specialisation.updated.configuration.system.services.gateway.idr.secrets.tls.sopsFile =
          lib.mkForce (certificates + "/vault-rotated.enc.json");
      };
      nodes.beta.environment.systemPackages = [openssl];
      nodes.beta.system.services = {
        app.idr.mesh.peers.${id} = {inherit psk;};
        local-cache = {
          imports = [top.self.modules.service.pdns-recursor];
          idr.network.join = "authority";
          idr.pdns-recursor.settings.recursor = {
            hint_file = "no";
            forward_zones = forward "::1" 5301;
          };
        };
      };

      testScript = ''
        ${meshFixture.script}

        def trust(machine, directory, service="resolver"):
            ds = machine.succeed(f"${pdns}/bin/pdnsutil --config-dir={directory} zone export-ds corp.test "
                                 "| awk '$6 == 2 { print $4, $5, $6, $7 }'").strip()
            assert ds
            ctl = f"${pdns-recursor}/bin/rec_control --socket-dir=/run/pdns-recursor-{service}"
            machine.succeed(inside(f"{ctl} clear-ta corp.test.", service))
            machine.succeed(inside(f"{ctl} add-ta corp.test. '{ds}'", service))

        def query(host, tcp=False, service="app", name="api", port=${toString client.port}):
            server = f"@{host} -p {port}" if host else ""
            return inside(f"${dig} +time=2 +tries=1 +dnssec +noall +comments +answer "
                          f"{'+tcp' if tcp else '+notcp'} {server} {name}.corp.test. A", service)

        def encrypted(transport, name="api", source="192.168.1.2"):
            return (f"${dig} -b {source} @192.168.1.1 +{transport} +time=2 +tries=1 +dnssec +noall +comments +answer "
                    f"+tls-hostname=vault.example.test +tls-ca=${certificates}/ca.pem {name}.corp.test. A")

        def subject(port, cn):
            return (f"openssl s_client -connect 192.168.1.1:{port} -servername vault.example.test "
                    f"</dev/null 2>/dev/null | openssl x509 -noout -subject | grep -Fx 'subject=CN={cn}'")

        def answer(machine, command, ip):
            machine.wait_until_succeeds(command + f" | grep -F '{ip}'", timeout=45)
            reply = machine.succeed(command)
            assert "status: NOERROR" in reply and " ad;" in reply and ip in reply, reply

        transports = ["tls", "https=/dns-query"]
        invocation = "systemctl show gateway.service -P InvocationID"
        with subtest("the DNS gateway answers over TLS and HTTPS from an authorized LAN address"):
            setup_mesh()
            beta.wait_for_unit("source1.service")
            beta.wait_for_unit("resolver.service")
            trust(beta, "${directory "1"}")
            alpha.wait_for_unit("gateway.service")
            alpha.fail("systemctl is-active resolver.service")
            gateway = alpha.succeed(invocation).strip()
            beta.succeed("ip address add 192.168.1.99/24 dev eth1")
            for transport in transports:
                answer(beta, encrypted(transport), "192.0.2.1")
                beta.fail(encrypted(transport, source="192.168.1.99"))
            for port in (853, 443):
                beta.succeed(subject(port, "first"))
            alpha.succeed(inside("curl -fsS http://127.0.0.1:8083/metrics", "gateway") +
                          " | grep -E '^dnsdist_queries [1-9]'")
            alpha.succeed("grep -E '^CapBnd:[[:space:]]+0+$' /proc/$(systemctl show gateway.service -P MainPID)/status")
            scores = alpha.succeed("systemd-analyze security --no-pager --threshold=15 gateway.service gateway-recursor.service")
            print([line for line in scores.splitlines() if "exposure level" in line])

        with subtest("two ready resolvers validate answers over UDP and TCP"):
            alpha.succeed("systemctl start resolver.service")
            alpha.wait_for_unit("source1.service")
            trust(alpha, "${directory "1"}")
            addresses = []
            for machine in members.values():
                link = json.loads(machine.succeed(inside("ip -j -6 addr show dev idr-mesh", "resolver")))
                address = link[0]["addr_info"][0]["local"]
                addresses.append(address)
                for tcp in (False, True):
                    answer(alpha, query(address, tcp), "192.0.2.1")
            alpha.wait_until_succeeds(inside("getent ahostsv6 ${client.host}") +
                                      " | awk '{print $1}' | sort -u | wc -l | grep -x 2", timeout=60)
            answer(alpha, query("${client.host}"), "192.0.2.1")

        with subtest("a peer without a DNS grant cannot query either replica"):
            beta.wait_until_succeeds(inside("getent ahostsv6 ${client.host}"), timeout=30)
            for address in addresses:
                beta.fail(query(address), query(address, True))

        with subtest("a standalone resolver validates its private upstream without a mesh ID"):
            beta.wait_for_unit("local-cache.service")
            beta.fail("test -e /run/idr-mesh-agent/registered/local-cache")
            trust(beta, "${directory "1"}", "local-cache")
            answer(beta, query("::1", service="local-cache"), "192.0.2.1")

        with subtest("a cached answer outlives its authority"):
            alpha.succeed("systemctl stop source1.service")
            alpha.fail(query("${nodes.alpha.idr.network.addresses.authority.ipv6}", service="resolver", port=5301))
            answer(alpha, query(addresses[0]), "192.0.2.1")
            alpha.succeed(inside("curl -fsS http://127.0.0.1:8082/metrics", "resolver") +
                          " | grep -E '^pdns_recursor_packetcache_hits [1-9]'")

        with subtest("forward zone reload invalidates the cache and checks the new signer"):
            resolver = "systemctl show resolver.service -P InvocationID"
            before = alpha.succeed(resolver).strip()
            alpha.succeed("/run/booted-system/specialisation/updated/bin/switch-to-configuration test", timeout=90)
            assert before and alpha.succeed(resolver).strip() == before
            alpha.wait_until_succeeds(query(addresses[0]) + " | grep 'status: SERVFAIL'", timeout=30)
            trust(alpha, "${directory "2"}")
            answer(alpha, query(addresses[0]), "192.0.2.2")
            beta.succeed("systemctl stop resolver.service")
            alpha.wait_until_succeeds(query("", name="fresh") + " | grep -F '192.0.2.2'", timeout=60)

        with subtest("the same gateway serves the renewed certificate and follows the replacement resolver"):
            for port in (853, 443):
                beta.wait_until_succeeds(subject(port, "rotated"), timeout=30)
            for transport in transports:
                answer(beta, encrypted(transport, name="fresh"), "192.0.2.2")
            assert gateway and alpha.succeed(invocation).strip() == gateway
      '';
    });
  };
}
