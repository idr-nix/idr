top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.pdns = pkgs.testers.runNixOSTest ({
      meshFixture,
      nodes,
      postgresqlFixture,
      ...
    }: let
      id = "d05000000001";
      apiKey = "public-test-pdns-key";
      fixtures = import ../../authelia/checks/fixtures.nix {pkgs = pkgs.pkgsLinux;};
      typed = suffix: {"@type" = "type.googleapis.com/envoy.extensions.${suffix}";};
      policy = config: config.system.services.app.idr.mta-sts."example.test";
      rrsets = changed:
        {
          "api.example.test.".A = {
            mode = "authoritative";
            ttl =
              if changed
              then 120
              else 60;
            records = [
              (
                if changed
                then "192.0.2.2"
                else "192.0.2.1"
              )
            ];
          };
          "api.example.test.".SSHFP = {
            mode = "authoritative";
            records = ["1 1 A12CfBBcA12CfBBcA12CfBBcA12CfBBcA12CfBBc"];
          };
          "proof.example.test.".TXT.records = ["\"zone\""];
          "external.example.test.".A = {
            mode = "observe";
            records = ["192.0.2.3"];
          };
          "old.example.test.".A =
            if changed
            then {mode = "retire";}
            else {records = ["192.0.2.4"];};
        }
        // lib.optionalAttrs (!changed) {
          "retained.example.test.".A.records = ["192.0.2.5"];
        };
      cached = {
        zone-cache-refresh-interval = 3;
        query-cache-ttl = 2;
        negquery-cache-ttl = 2;
        cache-ttl = 2;
      };
    in {
      name = "pdns";
      imports = [(lib.modules.importApply ../../postgresql/checks/fixture.nix {inherit top;})];

      nodes.alpha.system.services = {
        orders = {
          imports = [postgresqlFixture.orders];
          idr.postgresql.clients.dns = {
            meshId = id;
            inherit (postgresqlFixture) psk;
          };
        };
        app = {
          imports = [top.self.modules.service.dns-records];
          idr.dns.records = {
            alias = {
              name = "checkout.example.test.";
              type = "CNAME";
              records = ["api.example.test."];
            };
            proof = {
              name = "proof.example.test.";
              type = "TXT";
              records = ["\"app\""];
            };
          };
        };
      };

      defaults = {config, ...}: let
        primary = config.idr.network.addresses.authority.ipv6;
        secondary = config.idr.network.addresses.replica.ipv6;
        sts = policy config;
      in {
        imports = [(lib.modules.importApply ../../telemetry/checks/collector.nix {inherit top;})];
        idr.network.namespaces.replica = {};
        system.services.app = {
          imports = [top.self.modules.service.mta-sts];
          idr.mta-sts."example.test".mx = ["mx.example.test" "*.backup.test"];
        };
        system.services.ingress = {config, ...}: {
          imports = [top.self.modules.service.envoy];
          idr.network.join = "replica";
          idr.secrets.tls.exec = "cat ${fixtures}/wildcard.pem";
          idr.envoy.resources = {
            routes = [
              {
                name = "https";
                virtual_hosts = [sts.virtualHost];
              }
            ];
            secrets = [
              {
                name = "wildcard";
                tls_certificate = {
                  certificate_chain = config.idr.secrets.tls;
                  private_key = config.idr.secrets.tls;
                };
              }
            ];
            listeners = [
              {
                name = "https";
                address.socket_address = {
                  address = "::1";
                  port_value = 443;
                };
                filter_chains = [
                  {
                    transport_socket = {
                      name = "envoy.transport_sockets.tls";
                      typed_config =
                        typed "transport_sockets.tls.v3.DownstreamTlsContext"
                        // {
                          common_tls_context.tls_certificate_sds_secret_configs = [{name = "wildcard";}];
                        };
                    };
                    filters = [
                      {
                        name = "envoy.filters.network.http_connection_manager";
                        typed_config =
                          typed "filters.network.http_connection_manager.v3.HttpConnectionManager"
                          // {
                            stat_prefix = "https";
                            rds.route_config_name = "https";
                            http_filters = [
                              {
                                name = "envoy.filters.http.router";
                                typed_config = typed "filters.http.router.v3.Router";
                              }
                            ];
                          };
                      }
                    ];
                  }
                ];
              }
            ];
          };
        };
        system.services.authority = {config, ...}: {
          imports = [
            top.self.modules.service.pdns
            nodes.alpha.system.services.orders.idr.postgresql.clients.dns.module
          ];
          idr.mesh = {
            inherit id;
            rolling.enable = true;
          };
          idr.network.links.replica.inbound = lib.genAttrs ["udp" "tcp"] (proto: {
            inherit proto;
            port = 53;
          });
          idr.secrets.key = postgresqlFixture.value apiKey;
          idr.pdns = {
            postgresqlClient = "dns";
            settings =
              cached
              // {
                allow-axfr-ips = [secondary];
                api-key = config.idr.secrets.key;
                default-soa-content = "ns1.example.net. hostmaster.example.test. 0 6 3 604800 300";
              };
            provision = {
              interval = 3;
              zones."example.test." = {
                nameservers = ["ns1.example.net." "ns2.example.net."];
                imports = lib.attrValues nodes.alpha.system.services.app.idr.dns.records;
                rrsets = rrsets false // sts.rrsets;
              };
            };
          };
        };
        system.services.replica = {
          imports = [top.self.modules.service.pdns];
          idr.network.join = "replica";
          idr.dataDirs.default.path = "/srv/replica";
          idr.pdns = {
            settings =
              cached
              // {
                launch = "gsqlite3";
                secondary = true;
                query-local-address = secondary;
                allow-notify-from = [primary];
                xfr-cycle-interval = 3;
              };
            provision.zones."example.test." = {
              kind = "Slave";
              primaries = [primary];
            };
          };
        };
        specialisation.updated.configuration = {config, ...}: {
          system.services.app.idr.mta-sts."example.test".mode = "enforce";
          system.services.authority.idr.pdns.provision.zones."example.test.".rrsets =
            lib.mkForce (rrsets true // (policy config).rrsets);
        };
      };

      testScript = ''
        ${meshFixture.script}
        import base64
        import re
        import shlex

        lease_file = "/run/idr-mesh/leases/pdns-provision.json"
        lease = inside(f"jq -e '.held and .until > now' {lease_file}", "authority")
        metrics = "/run/pdns-provision-authority/metrics.prom"
        zone = "http://127.0.0.1:8081/api/v1/servers/localhost/zones/example.test."

        def api(options=""):
            return inside(f"curl -fsS --max-time 5 -H 'X-API-Key: ${apiKey}' {options} {zone}", "authority")

        def dig(name, kind="A", tcp=False, secondary=False):
            host = "::1" if secondary else "authority.link.idr"
            return inside(f"${lib.getExe' pkgs.pkgsLinux.dig "dig"} +short +time=2 +tries=1 +norecurse "
                          f"{'+tcp' if tcp else '+notcp'} @{host} {name}.example.test. {kind}", "replica")

        def answer(machine, ip, secondary=False):
            for tcp in (False, True):
                machine.wait_until_succeeds(dig("api", tcp=tcp, secondary=secondary) +
                    f" | grep -Fx {ip}", timeout=90)

        def serial(machine):
            return json.loads(machine.succeed(api()))["serial"]

        def check_policy(machine, mode):
            fetch = ("curl --silent --show-error --noproxy '*' --max-time 5 --cacert ${fixtures}/ca.pem "
                     "--resolve mta-sts.example.test:443:[::1] --write-out '%{http_code} %{content_type}' "
                     "https://mta-sts.example.test/.well-known/mta-sts.txt")
            machine.wait_for_unit("ingress.service")
            body = base64.b64decode(machine.succeed(inside(fetch + " | base64 -w0", "replica")))
            assert body == (f"version: STSv1\r\nmode: {mode}\r\nmx: *.backup.test\r\n"
                            "mx: mx.example.test\r\nmax_age: 86400\r\n200 text/plain").encode(), body
            txt = machine.succeed(dig("_mta-sts", "TXT")).strip()
            assert re.fullmatch(r'"v=STSv1; id=[a-zA-Z0-9]{1,32}"', txt), txt
            return txt

        with subtest("both servers initialize PostgreSQL concurrently and serve the same zone"):
            start_all()
            alpha.wait_for_unit("idr-etcd-rbac-main.service")
            alpha.wait_until_succeeds("jq -e .ready /run/idr-mesh-readiness/orders/status.json", timeout=120)
            for machine in members.values():
                machine.wait_for_unit("replica.service")
                answer(machine, "192.0.2.1")
                assert machine.succeed(dig("checkout", "CNAME")).strip() == "api.example.test."
                assert machine.succeed(dig("api", "SSHFP")).strip()
                assert machine.succeed(dig("old")).strip() == "192.0.2.4"
                machine.fail(inside("curl -fsS --max-time 2 http://authority.link.idr:8081/metrics", "replica"))
                machine.wait_until_succeeds(inside("curl -fsS http://127.0.0.1:8081/metrics", "authority") +
                    " | grep -E '^pdns_auth_udp_queries [1-9]'", timeout=30)
            owners = [machine for machine in members.values() if machine.execute(lease)[0] == 0]
            assert len(owners) == 1
            owner = owners[0]
            survivor = beta if owner is alpha else alpha
            answer(survivor, "192.0.2.1", secondary=True)

        with subtest("a new writer repairs missing values beside an external TXT record"):
            owner.succeed("systemctl stop idr-mesh-netns@authority.service")
            survivor.wait_until_succeeds(lease, timeout=60)
            answer(survivor, "192.0.2.1")
            manual = {"rrsets": [
                {"name": f"{name}.example.test.", "type": kind, "ttl": 300, "changetype": "REPLACE",
                 "records": [{"content": value, "disabled": False}]}
                for name, kind, value in [("proof", "TXT", '"external"'), ("external", "A", "192.0.2.99")]
            ]}
            survivor.succeed(api("-X PATCH -H 'Content-Type: application/json' -d " + shlex.quote(json.dumps(manual))))
            proof = dig("proof", "TXT")
            survivor.wait_until_succeeds(proof + " | grep -Fx '\"external\"'", timeout=30)
            survivor.wait_until_succeeds(proof + " | grep -Fx '\"app\"'", timeout=30)
            assert set(survivor.succeed(proof).splitlines()) == {'"app"', '"zone"', '"external"'}
            assert survivor.succeed(dig("external")).strip() == "192.0.2.99"

        with subtest("a deployment changes the address and TTL, retaining omitted records on return"):
            previous = check_policy(survivor, "testing")
            original = serial(survivor)
            invocation = "systemctl show authority -P InvocationID"
            before = survivor.succeed(invocation)
            survivor.succeed("/run/booted-system/specialisation/updated/bin/switch-to-configuration test", timeout=90)
            answer(survivor, "192.0.2.2")
            assert check_policy(survivor, "enforce") != previous
            assert survivor.succeed(invocation) == before
            records = json.loads(survivor.succeed(api()))["rrsets"]
            current = next(r for r in records if r["name"] == "api.example.test." and r["type"] == "A")
            assert current["ttl"] == 120 and [r["content"] for r in current["records"]] == ["192.0.2.2"]
            updated = serial(survivor)
            assert updated > original
            owner.succeed("systemctl start --no-block authority.service")
            answer(owner, "192.0.2.2")
            owner.wait_until_succeeds("jq -e .ready /run/idr-mesh-readiness/authority/status.json", timeout=60)
            assert owner.succeed(dig("retained")).strip() == "192.0.2.5"
            passes = inside(f"awk '/^idr_pdns_provision_reconciliations_total / {{print $2}}' {metrics}", "authority-provision")
            count = int(float(survivor.succeed(passes)))
            survivor.wait_until_succeeds(passes + f" | awk '$1 > {count} {{ok=1}} END {{exit !ok}}'", timeout=30)
            survivor.succeed(inside(f"grep -Fx 'idr_pdns_provision_drift 1' {metrics}", "authority-provision"))
            assert serial(owner) == updated
            assert owner.succeed(dig("external")).strip() == "192.0.2.99"
            answer(survivor, "192.0.2.2", secondary=True)

        with subtest("the older declaration stays read-only when the current writer leaves"):
            expiry = survivor.succeed(inside(f"jq .until {lease_file}", "authority")).strip()
            survivor.succeed("systemctl stop idr-mesh-netns@authority.service")
            owner.wait_until_succeeds(f"test $(date +%s) -gt {int(expiry) + 4}", timeout=30)
            owner.succeed(inside(f"jq -e '.held == false' {lease_file}", "authority"))
            answer(owner, "192.0.2.2")
            owner.succeed(dig("old").replace("+short", "+comments") + " | grep 'status: NXDOMAIN'")
            assert serial(owner) == updated

        with subtest("a private SQLite secondary serves the transfer after PostgreSQL stops"):
            survivor.fail("test -e /run/idr-mesh-agent/registered/replica")
            alpha.succeed("systemctl stop orders.service")
            alpha.fail("systemctl is-active orders.service")
            survivor.succeed("systemctl restart replica.service")
            answer(survivor, "192.0.2.2", secondary=True)
            assert set(survivor.succeed(dig("proof", "TXT", secondary=True)).splitlines()) == {
                '"app"', '"zone"', '"external"'
            }
      '';
    });
  };
}
