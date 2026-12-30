top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.acme-dns = pkgs.testers.runNixOSTest {
      name = "acme-dns";
      nodes.machine = {
        config,
        pkgs,
        ...
      }: let
        acme = pkgs.path + "/nixos/tests/common/acme/server";
        connection = "host=/run/postgresql dbname=validation user=validation sslmode=disable";
        pebble = pkgs.writers.writeJSON "pebble.json" {
          pebble = {
            listenAddress = "127.0.0.1:14000";
            managementListenAddress = "127.0.0.1:15000";
            certificate = "${acme}/acme.test.cert.pem";
            privateKey = "${acme}/acme.test.key.pem";
            httpPort = 8088;
            tlsPort = 5001;
          };
        };
      in {
        imports = with top.self.modules.nixos; [sops secrets systemd mesh];
        _module.args.inputs = top.inputs;
        virtualisation.memorySize = 2048;
        environment.systemPackages = [pkgs.dig pkgs.jq pkgs.lego pkgs.openssl];
        networking.hosts."127.0.0.1" = ["acme.test"];
        security.pki.certificateFiles = ["${acme}/ca.cert.pem"];
        services.postgresql = {
          enable = true;
          authentication = lib.mkForce ''
            local validation validation scram-sha-256
            local all postgres peer
          '';
          initialScript = pkgs.writeText "validation.sql" ''
            CREATE USER validation PASSWORD 'fixture-password';
          '';
        };
        idr.network.namespaces.issuer = {};
        system.services = {
          validation = {
            imports = [top.self.modules.service.acme-dns];
            idr.network.join = "issuer";
            idr.dataDirs.default.path = "/srv/validation";
            idr.acme-dns = {
              settings.general = {
                domain = "validation.example.net";
                nsname = "ns.example.net";
                nsadmin = "ops.example.net";
              };
              delegations."old.example.test".subdomain = "old";
            };
          };
          shared = {
            imports = [top.self.modules.service.acme-dns];
            idr.network.join = "issuer";
            idr.acme-dns = {
              settings = {
                general = {
                  domain = "shared.example.net";
                  nsname = "ns.example.net";
                  nsadmin = "ops.example.net";
                  listen = ":5303";
                };
                database = {
                  engine = "postgres";
                  connection = lib.mkDefault {exec = "printf '${connection} password=fixture-password'";};
                };
                api = {
                  port = 8443;
                  tls = "cert";
                  tls_cert_fullchain = "${acme}/acme.test.cert.pem";
                  tls_cert_privkey.exec = "cat ${acme}/acme.test.key.pem";
                  disable_registration = false;
                };
              };
            };
          };
          parent = {
            imports = [top.self.modules.service.pdns];
            idr.network.join = "issuer";
            idr.dataDirs.default.path = "/srv/parent";
            idr.pdns = {
              settings = {
                local-port = 5301;
                local-address = "127.0.0.1";
                launch = "gsqlite3";
                api-key.exec = "printf public-test-key";
                zone-cache-refresh-interval = 1;
                query-cache-ttl = 1;
                negquery-cache-ttl = 1;
              };
              provision.zones."example.test." = {
                nameservers = ["ns.example.net."];
                imports = lib.attrValues config.system.services.validation.idr.dns.records;
              };
            };
          };
          resolver = {
            imports = [top.self.modules.service.pdns-recursor];
            idr.network.join = "issuer";
            idr.pdns-recursor.settings = {
              incoming.port = 5302;
              dnssec.validation = "off";
              recursor = {
                hint_file = "no";
                forward_zones = [
                  {
                    zone = "example.test.";
                    forwarders = ["127.0.0.1:5301"];
                  }
                  {
                    zone = "validation.example.net.";
                    forwarders = ["127.0.0.1:53"];
                  }
                ];
              };
            };
          };
          ca = {
            idr.network.join = "issuer";
            process.argv = ["${pkgs.pebble}/bin/pebble" "-config" pebble "-dnsserver" "127.0.0.1:5302"];
            systemd.service = {
              environment = {
                PEBBLE_VA_NOSLEEP = "1";
                PEBBLE_WFE_NONCEREJECT = "0";
              };
              serviceConfig.DynamicUser = true;
            };
          };
        };
        specialisation.register.configuration.system.services = {
          validation.idr.acme-dns.settings.api.disable_registration = false;
          shared.idr.acme-dns = {
            settings.database = {inherit connection;};
            databasePassword.exec = "printf fixture-password";
          };
        };
      };

      testScript = ''
        import json
        import shlex
        from datetime import timedelta

        inside = 'nsenter --target "$(systemctl show validation -P MainPID)" --net -- '
        api = "http://127.0.0.1:8080"
        shared = "https://acme.test:8443"
        web = "curl --fail --silent --show-error --max-time 10 "
        accounts = "/root/dns.json"
        domain = "app.example.test"
        issue = (
            inside + f"env ACME_DNS_API_BASE={api} ACME_DNS_STORAGE_PATH={accounts} LEGO_PATH=/root/lego "
            + "LEGO_DISABLE_CNAME_SUPPORT=true "
            + "lego run --server https://acme.test:14000/dir -a -m ops@example.test --key-type ec256 "
            + "--dns acme-dns --dns.resolvers 127.0.0.1:5302 --dns.propagation.wait 1s "
            + f"-d {domain} >/root/lego.log 2>&1"
        )
        switch = "/run/booted-system/specialisation/register/bin/switch-to-configuration test"

        def ready():
            machine.wait_for_unit("validation.service")
            machine.wait_until_succeeds(inside + web + api + "/health", timeout=timedelta(seconds=20))

        def query(name, kind="TXT", port=53, tcp=False):
            return inside + f"dig +short +time=1 +tries=1 {'+tcp' if tcp else '+notcp'} @127.0.0.1 -p {port} {name} {kind}"

        def update(url, registration, subdomain):
            data = {"subdomain": subdomain, "txt": "Z"*43}
            return machine.succeed(
                """jq -r '"X-Api-User: " + .username, "X-Api-Key: " + .password' """ + registration + " | "
                + inside + "curl -sS -o /dev/null -w '%{http_code}' -H @- -d "
                + shlex.quote(json.dumps(data)) + f" {url}/update"
            ).strip()

        machine.start()
        with subtest("the private API declines registration until enabled"):
            ready()
            machine.fail(web + api + "/health", inside + web + "-X POST " + api + "/register")
            result = machine.succeed("systemd-analyze security --threshold=15 --no-pager validation.service")
            print(result.splitlines()[-1])
            cname = query("_acme-challenge.old.example.test", "CNAME", 5301)
            machine.wait_until_succeeds(cname + " | grep -Fx old.validation.example.net.", timeout=timedelta(seconds=45))

        with subtest("a secret connection string waits for the database on first start"):
            machine.wait_for_unit("postgresql-setup.service")
            machine.wait_until_succeeds('test "$(systemctl show shared -P NRestarts)" -gt 0', timeout=timedelta(seconds=30))
            machine.fail(inside + web + shared + "/health", "journalctl -b -u shared | grep -F fixture-password")
            machine.succeed("runuser -u postgres -- createdb -O validation validation")
            machine.wait_until_succeeds(inside + web + shared + "/health", timeout=timedelta(seconds=60))
            print(machine.succeed("systemd-analyze security --threshold=15 --no-pager shared.service").splitlines()[-1])
            machine.succeed(inside + web + f"-X POST {shared}/register >/root/shared.json")
            label = machine.succeed("jq -er .subdomain /root/shared.json").strip()
            assert machine.succeed("jq -er .fulldomain /root/shared.json").strip() == f"{label}.shared.example.net"

        with subtest("the same registration works with a separate PostgreSQL password"):
            machine.succeed(switch, timeout=timedelta(seconds=90))
            ready()
            machine.wait_until_succeeds(inside + web + shared + "/health", timeout=timedelta(seconds=30))
            assert update(shared, "/root/shared.json", label) == "200"

        with subtest("Lego registers a scoped account and requests delegation"):
            machine.wait_until_succeeds(inside + web + "https://acme.test:14000/dir", timeout=timedelta(seconds=30))
            # Pebble forgets its own ACME accounts at reboot.
            machine.fail(issue.replace("LEGO_PATH=/root/lego", "LEGO_PATH=/root/bootstrap"))
            machine.succeed("grep -F 'CNAME' /root/lego.log", f'test "$(stat -c %a {accounts})" = 600')
            target = machine.succeed(f"jq -er '.[\"{domain}\"].fulldomain' {accounts}").strip()
            assert target.endswith(".validation.example.net")
            # A fresh registration chooses its label at runtime. Publish
            # its CNAME in the same parent as the declared one above.
            rrset = {"name": f"_acme-challenge.{domain}.", "type": "CNAME", "ttl": 60,
                     "changetype": "REPLACE", "records": [{"content": target+".", "disabled": False}]}
            machine.succeed(inside + web + "-X PATCH -H 'X-API-Key: public-test-key' -H 'Content-Type: application/json' "
                            + "-d " + shlex.quote(json.dumps({"rrsets": [rrset]}))
                            + " http://127.0.0.1:8081/api/v1/servers/localhost/zones/example.test.")
            machine.succeed(inside + web + f"-X POST {api}/register >/root/other.json")

        with subtest("the authority keeps the registration and Lego can issue with registration closed"):
            machine.shutdown()
            machine.start()
            ready()
            machine.fail(inside + web + "-X POST " + api + "/register")
            machine.wait_for_unit("resolver.service")
            machine.wait_until_succeeds(query("_acme-challenge." + domain, "CNAME", 5301) + f" | grep -Fx {target}.", timeout=timedelta(seconds=45))
            machine.wait_until_succeeds(inside + web + "https://acme.test:14000/dir", timeout=timedelta(seconds=30))
            machine.succeed(issue, timeout=timedelta(seconds=60))
            assert "does match certificate" in machine.succeed(f"openssl x509 -in /root/lego/certificates/{domain}.crt -noout -checkhost {domain}")
            txt = machine.succeed(query(target)).strip()
            assert len(txt.strip('"')) == 43 and txt == machine.succeed(query(target, tcp=True)).strip()

        with subtest("another registration cannot replace this challenge"):
            assert update(api, "/root/other.json", target.split(".")[0]) == "401"
            assert machine.succeed(query(target)).strip() == txt

      '';
    };
  };
}
