# The guide's gateway with its applications: submission over the mesh, the
# sender check, DKIM, direct and provider delivery, mail that an application
# receives, a log hook, a local scrape, a reload, and the gateway's
# files.
top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    inherit (pkgs) pkgsLinux;
    gatewayId = "eeeeeeeeeeee";
    billingId = "aaaaaaaaaaaa";
    shopId = "bbbbbbbbbbbb";
    alertsId = "a1e100000001";
    monitorId = "cccccccccccc";
    python = pkgsLinux.python3.withPackages (p: [p.aiosmtpd p.dkimpy p.dnspython]);
    sink = "${python}/bin/python3 ${./sink.py}";
    # PowerDNS needs the public halves during evaluation, before any build.
    pairs = import "${top.inputs.nixpkgs}/nixos/tests/tinc/snakeoil-keys.nix";
    dkimDomain = "Example.COM";
    signingKey = pair: {
      privateKey.exec = "cat ${pkgsLinux.writeText "dkim.pem" pair.rsaPrivate}";
      publicKey = lib.concatStrings (lib.filter (line: !lib.hasPrefix "-----" line) (lib.splitString "\n" pair.rsaPublic));
    };
    # The provider's certificate, from an authority that the gateway's machine
    # trusts, and a self-signed one of billing's server.
    keys = pkgsLinux.runCommand "kumomta-check-keys" {nativeBuildInputs = [pkgsLinux.openssl];} ''
      mkdir $out
      openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -keyout ca.key -out $out/ca.pem -days 36500 -subj /CN=test-ca
      openssl req -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -keyout $out/provider.key -out provider.csr -subj /CN=smtp.provider.example
      printf 'subjectAltName=DNS:smtp.provider.example\n' > ext
      openssl x509 -req -in provider.csr -CA $out/ca.pem -CAkey ca.key -CAcreateserial -out $out/provider.pem -days 36500 -extfile ext
      openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -keyout $out/billing.key -out $out/billing.pem -days 36500 -subj /CN=billing
      chmod 0644 $out/*
    '';
    verify = pkgsLinux.writeText "verify.py" ''
      import dkim, dns.resolver, json, sys
      record = json.load(open(sys.argv[1]))
      resolver = dns.resolver.Resolver(configure=False)
      resolver.nameservers = ["127.0.0.1"]
      def lookup(name, timeout=5):
          assert name == f"{sys.argv[2]}._domainkey.example.com.".encode(), name
          answer, = resolver.resolve(name.decode(), "TXT", lifetime=timeout)
          return b"".join(answer.strings)
      assert dkim.verify(record["data"].encode(), dnsfunc=lookup)
    '';
    # Stores the records that it gets, one file each.
    events = pkgsLinux.writeText "events.py" ''
      import http.server, os, socket, sys, uuid
      store = sys.argv[1]
      class Handler(http.server.BaseHTTPRequestHandler):
          def do_POST(self):
              body = self.rfile.read(int(self.headers["Content-Length"]))
              with open(os.path.join(store, uuid.uuid4().hex + ".json"), "wb") as f:
                  f.write(body)
              self.send_response(200)
              self.end_headers()
      class Server(http.server.ThreadingHTTPServer):
          address_family = socket.AF_INET6
      Server(("::", 8080), Handler).serve_forever()
    '';
    secret = text: {
      exec = "printf %s ${text}";
      secrets = {};
    };
    application = {
      systemd.service = {
        wantedBy = lib.mkOverride 900 [];
        serviceConfig.DynamicUser = true;
      };
    };
  in {
    checks.kumomta = pkgs.testers.runNixOSTest ({
      meshFixture,
      nodes,
      ...
    }: let
      psk = secret meshFixture.psk;
    in {
      imports = [(lib.modules.importApply ../../mesh/checks/fixture.nix {inherit top;})];
      name = "kumomta";

      defaults = {
        environment.systemPackages = [pkgsLinux.swaks];
        networking.firewall.filterForward = true;
      };

      nodes = {
        # The internet: DNS, an MX host, a provider and a sender.
        alpha = {
          networking.firewall.trustedInterfaces = ["eth1"];
          environment.systemPackages = [python];
          idr.network.namespaces.authority = {};
          system.services.authority = {
            imports = [top.self.modules.service.pdns];
            idr.network.join = "authority";
            idr.dataDirs.default.path = "/data/authority";
            idr.pdns.provision.zones."example.com." = {
              nameservers = ["ns1.example.net."];
              imports = lib.attrValues nodes.beta.system.services.mail.idr.dns.records;
            };
          };
          services.dnsmasq = {
            enable = true;
            resolveLocalQueries = false;
            settings = {
              listen-address = "192.168.1.1";
              bind-dynamic = true;
              no-resolv = true;
              host-record = ["smtp.provider.example,192.168.1.1" "mx.customer.example,192.168.1.1"];
              # dnsmasq refuses what it does not know, as the provider's MX.
              mx-host = ["customer.example,mx.customer.example,10" "smtp.provider.example,smtp.provider.example,10"];
            };
          };
          systemd.services = {
            mx = {
              wantedBy = ["multi-user.target"];
              serviceConfig.ExecStart = "${sink} --host 192.168.1.1 --port 25 --store /var/lib/mx";
            };
            provider = {
              wantedBy = ["multi-user.target"];
              serviceConfig.ExecStart = "${sink} --host 192.168.1.1 --port 587 --store /var/lib/provider --users ${pkgsLinux.writeText "users" "relay:provider-password\n"} --cert ${keys}/provider.pem --key ${keys}/provider.key";
            };
          };
        };

        beta = {config, ...}: let
          mail = config.system.services.mail.idr.kumomta.clients;
        in {
          imports = [
            (lib.modules.importApply ../../telemetry/checks/collector.nix {
              inherit top;
              meshId = monitorId;
            })
          ];
          security.pki.certificateFiles = ["${keys}/ca.pem"];
          environment.systemPackages = [top.self.packages.${pkgsLinux.stdenv.hostPlatform.system}.idr-kumomta pkgsLinux.zstd pkgsLinux.sqlite];
          idr.network.dns.nameservers = ["192.168.1.1"];
          system.services = {
            inbox = {
              imports = [config.system.services.mail.idr.kumomta.capture.module application];
              idr.dataDirs.default.path = "/data/inbox";
            };
            mail = {config, ...}: {
              imports = [top.self.modules.service.kumomta application];
              idr.mesh.id = gatewayId;
              idr.dataDirs.default.path = "/data/mail";
              idr.dataDirs.tsa.path = "/data/tsa";
              idr.network.links.physical.publish.smtp = {
                proto = "tcp";
                sources = top.idr-lib.allNetworks;
                port = 25;
              };
              idr.network.links.physical.routes = {
                mta-sts.enable = false;
                submission = {
                  proto = "tcp";
                  port = 587;
                  masquerade = true;
                  destinations = top.idr-lib.allNetworks;
                };
              };
              idr.secrets.provider = secret "provider-password";
              idr.kumomta = {
                hostname = "mx.example.com";
                capture = {
                  mode = "copy";
                  meshId = "dddddddddddd";
                  inherit psk;
                };
                clients = {
                  billing = {
                    meshId = billingId;
                    inherit psk;
                    senders = ["example.com"];
                    receive = {
                      domains = ["billing.example.com" "*.billing.example.com"];
                      port = 2525;
                    };
                  };
                  shop = {
                    meshId = shopId;
                    inherit psk;
                    senders = ["shop.example" "*"];
                  };
                  alerts = {
                    meshId = alertsId;
                    inherit psk;
                    senders = ["alerts@example.com"];
                  };
                };
                dkimKeys.${dkimDomain} = {
                  s1 = signingKey pairs.static // {sign = true;};
                  s2 = signingKey pairs.dynamic1;
                };
                queues.queue = {
                  default.retry_interval = "5s";
                  "held.example".protocol.smtp.mx_list = [
                    {
                      name = "mx.customer.example";
                      addr = "192.168.1.1:25";
                    }
                  ];
                  "partner.example".routing_domain = "smtp.provider.example";
                };
                shaping."smtp.provider.example" = {
                  mx_rollup = false;
                  smtp_port = 587;
                  enable_tls = "Required";
                  smtp_auth_plain_username = "relay";
                  smtp_auth_plain_password = config.idr.secrets.provider;
                };
                tsa.enable = true;
                policy = ''
                  kumo.on('should_enqueue_log_record', function(msg, hook_name)
                    if hook_name == 'billing-events' and msg:get_meta('log_record').meta.tenant ~= 'billing' then
                      return false
                    end
                  end)
                  local log_hooks = require 'policy-extras.log_hooks'
                  log_hooks:new_json {
                    name = 'billing-events',
                    url = 'http://${billingId}.mesh:8080/mail-events',
                    log_parameters = { meta = { 'tenant', 'invoice' } },
                  }

                  kumo.on('smtp_server_split_transaction', function(msg)
                    if msg:recipient_list()[1].domain == 'blocked.example' then
                      return {}
                    end
                  end)

                  kumo.on('requeue_message', function(msg)
                    if msg:recipient_list()[1].domain == 'partner.example' then
                      msg:set_meta('queue', 'customer.example')
                    end
                  end)

                  kumo.on('smtp_server_message_received', function(msg)
                    local invoice = msg:get_first_named_header_value 'X-Invoice'
                    if invoice == 'blocked' then
                      kumo.reject(550, 'invoice blocked')
                    end
                    if invoice then
                      msg:set_meta('invoice', invoice)
                      msg:remove_all_named_headers 'X-Invoice'
                    end
                  end)
                '';
              };
            };
            billing = {
              imports = [top.self.modules.service.mesh mail.billing.module application];
              idr.mesh.id = billingId;
              idr.mesh.peers.${gatewayId}.inbound.http = {
                proto = "tcp";
                port = 8080;
              };
              idr.mesh.units = ["events"];
              process.argv = ["${python}/bin/python3" "${./sink.py}" "--port" "2525" "--store" "/var/lib/billing/mail" "--cert" "${keys}/billing.pem" "--key" "${keys}/billing.key"];
              systemd.service.serviceConfig.StateDirectory = "billing";
              systemd.services.events.serviceConfig = {
                ExecStart = "${python}/bin/python3 ${events} /var/lib/billing-events";
                DynamicUser = true;
                StateDirectory = "billing-events";
              };
            };
            shop = {
              imports = [top.self.modules.service.mesh mail.shop.module application];
              idr.mesh.id = shopId;
              process.argv = [(lib.getExe' pkgsLinux.coreutils "sleep") "infinity"];
            };
            alertmanager = {config, ...}: let
              client = config.idr.kumomta-client.alerts;
            in {
              imports = [top.self.modules.service.alertmanager mail.alerts.module application];
              idr.mesh.id = alertsId;
              idr.alertmanager.settings = {
                route = {
                  receiver = "ops-mail";
                  group_by = ["alertname"];
                  group_wait = "1s";
                  group_interval = "3s";
                };
                receivers = [
                  {
                    name = "ops-mail";
                    email_configs = [
                      {
                        smarthost = "${client.host}:${toString client.port}";
                        require_tls = false;
                        from = lib.head mail.alerts.senders;
                        to = "ops@example.com";
                        send_resolved = true;
                      }
                    ];
                  }
                ];
              };
            };
          };
          specialisation.local.configuration.system.services.mail.idr.kumomta.capture.mode = lib.mkForce "local";
          specialisation.reload.configuration.system.services.inbox.idr.mailpit.retention = {
            maxAge = "1h";
            maxMessages = 2;
          };
          # A sender and a queue setting more, applied by a reload.
          specialisation.reload.configuration.system.services.mail.idr.kumomta = {
            dkimKeys.${dkimDomain} = {
              s1.sign = lib.mkForce false;
              s2.sign = true;
            };
            clients.billing.senders = ["extra.example"];
            queues.queue.default.max_age = "2 days";
          };
        };
      };

      testScript =
        meshFixture.script
        + ''
          import json, time

          def stored(machine, directory):
              out = machine.succeed(f"cat {directory}/*.json 2>/dev/null | jq -c . || true").strip()
              return [json.loads(line) for line in out.splitlines() if line]

          def diagnose():
              print(beta.execute("journalctl -u mail --no-pager | tail -n 60")[1])
              print(beta.execute("idr-kumomta mail queue-summary")[1])
              print(beta.execute("zstdcat -f /var/lib/private/kumomta-mail/logs/* | jq -c '{type, recipient, queue, response: .response.content}' | tail -n 20")[1])

          def wait_stored(machine, directory, predicate, what, timeout=60):
              deadline = time.time() + timeout
              while time.time() < deadline:
                  for record in stored(machine, directory):
                      if predicate(record):
                          return record
                  time.sleep(1)
              diagnose()
              raise Exception(f"not stored in {directory}: {what}")

          def submit(workload, sender, recipient, author=None, extra=""):
              header = f"--header 'From: {author or sender}' --header 'Subject: test {time.time()}'"
              return beta.execute(inside(
                  f"swaks -6 --server ${gatewayId}.mesh --port 25 --from '{sender}' --to '{recipient}' {header} {extra} --body hello 2>&1",
                  workload,
              ))

          def verify_mail(recipient, selector):
              return inside(f"python3 ${verify} $(grep -l {recipient}@customer.example /var/lib/mx/*.json) {selector}", "authority")

          start_all()
          alpha.wait_for_unit("idr-etcd-rbac-main.service")
          for unit in ["mx", "provider", "dnsmasq", "authority"]:
              alpha.wait_for_unit(f"{unit}.service")
          beta.succeed("test ! -e /data/mail/data/spool")
          services = ["mail", "billing", "shop", "alertmanager"]
          for service in services:
              beta.succeed(f"systemctl start --no-block {service}.service")
          for service in services:
              beta.wait_for_unit(f"{service}.service")
              wait_registered(beta, service)
          for workload in ["billing", "shop"]:
              beta.wait_until_succeeds(inside("swaks -6 --server ${gatewayId}.mesh --port 25 --quit-after EHLO", workload), timeout=90)

          with subtest("disk monitoring finds both spools on the first start"):
              journal = beta.succeed("journalctl -b -u mail.service -o cat --no-pager")
              assert "statvfs(/var/lib/kumomta-mail/spool/" not in journal, journal

          with subtest("a client's mail goes out signed, over a connection without STARTTLS"):
              ehlo = beta.succeed(inside("swaks -6 --server ${gatewayId}.mesh --port 25 --quit-after EHLO 2>&1", "billing"))
              assert "STARTTLS" not in ehlo, ehlo
              status, out = submit("billing", "invoices@example.com", "someone@customer.example")
              assert status == 0, out
              wait_stored(alpha, "/var/lib/mx", lambda r: r["to"] == ["someone@customer.example"], "billing's mail")
              alpha.wait_until_succeeds(verify_mail("someone", "s1"), timeout=60)

          with subtest("the gateway refuses senders that a client may not use, signs none that only * allows, and refuses relaying"):
              status, out = submit("billing", "invoices@example.com", "x@customer.example", author="x@shop.example")
              assert status != 0 and "451 4.7.1" in out, out
              status, out = submit("billing", "invoices@example.com", "x@customer.example", extra="--add-header 'From: x@shop.example'")
              assert status != 0 and "550 5.6.0" in out, out
              status, out = submit("billing", "x@shop.example", "x@customer.example")
              assert status != 0 and "451 4.7.1" in out, out
              status, out = submit("billing", "<>", "null@customer.example", author="notices@example.com")
              assert status == 0, out
              wait_stored(alpha, "/var/lib/mx", lambda r: r["to"] == ["null@customer.example"], "the null sender's mail")
              authors = "ceo@example.com, orders@shop.example"
              status, out = submit("shop", "orders@shop.example", "unsigned@customer.example",
                                   author=authors, extra="--header 'Sender: orders@shop.example'")
              assert status == 0, out
              record = wait_stored(alpha, "/var/lib/mx", lambda r: r["to"] == ["unsigned@customer.example"], "shop's mail")
              assert f"From: {authors}" in record["data"] and "Sender: orders@shop.example" in record["data"], record
              assert "DKIM-Signature" not in record["data"], record
              status, out = alpha.execute("swaks --server 192.168.1.2 --port 25 --from a@internet.example --to b@customer.example 2>&1")
              assert status != 0 and "relaying" in out.lower(), out

          with subtest("mail for a received domain reaches the client over the mesh"):
              status, out = alpha.execute("swaks --server 192.168.1.2 --port 25 --from a@internet.example --to support@billing.example.com 2>&1")
              assert status == 0, out
              record = wait_stored(beta, "/var/lib/private/billing/mail", lambda r: r["from"] == "a@internet.example", "the internet's mail")
              assert not record["tls"], record
              status, out = submit("shop", "orders@shop.example", "support@eu.billing.example.com")
              assert status == 0, out
              wait_stored(beta, "/var/lib/private/billing/mail", lambda r: r["from"] == "orders@shop.example", "shop's mail to billing")

          with subtest("queue and shaping data route to a provider, and the policy posts events"):
              status, out = submit("billing", "invoices@example.com", "nobody@blocked.example")
              assert status != 0 and "550 5.7.1" in out, out
              status, out = submit("billing", "invoices@example.com", "blocked@partner.example", extra="--header 'X-Invoice: blocked'")
              assert status != 0 and "invoice blocked" in out, out
              status, out = submit("billing", "invoices@example.com", "ap@partner.example", extra="--header 'X-Invoice: 42'")
              assert status == 0, out
              record = wait_stored(alpha, "/var/lib/provider", lambda r: r["to"] == ["ap@partner.example"], "the provider's mail")
              assert record["auth"] == "relay" and record["tls"], record
              assert "X-Invoice" not in record["data"], record
              beta.wait_until_succeeds(
                  "cat /var/lib/private/billing-events/*.json | jq -se 'any(.[]; .type == \"Delivery\" and .meta.invoice == \"42\")'",
                  timeout=60,
              )
              beta.succeed("cat /var/lib/private/billing-events/*.json | jq -se 'all(.[]; .meta.tenant == \"billing\")'")

          def inbox(path="messages"):
              return inside(f"curl -fsS http://[::1]:8025/api/v1/{path}", "inbox")

          with subtest("capture retries independently and stores accepted mail before policy and signing"):
              beta.succeed("idr-kumomta mail queue-summary | grep idr-capture")
              beta.succeed("systemctl start inbox")
              wait_registered(beta, "inbox")
              beta.wait_until_succeeds(inbox() + " | jq -e '.total == 6'", timeout=90)
              messages = json.loads(beta.succeed(inbox()))["messages"]
              recipients = {m["To"][0]["Address"]: m["ID"] for m in messages}
              assert set(recipients) == {"ap@partner.example", "someone@customer.example", "null@customer.example", "unsigned@customer.example", "support@billing.example.com", "support@eu.billing.example.com"}, recipients
              alpha.fail("grep -l ap@partner.example /var/lib/mx/*.json")
              raw = beta.succeed(inbox("message/" + recipients["ap@partner.example"] + "/raw"))
              assert "X-Invoice: 42" in raw and "DKIM-Signature" not in raw, raw

          with subtest("the local collector scrapes the gateway"):
              beta.wait_for_unit("telemetry-collector.service")
              address = "${nodes.beta.system.services.telemetry-collector.idr.telemetry.collector.inventory.sources.mail.metrics.kumomta.address}"
              beta.wait_until_succeeds(inside(f"curl -fsS http://{address}/metrics | grep -F 'total_messages_delivered{{service=\"smtp_client\"}}' >/dev/null", "telemetry-collector"), timeout=60)

          with subtest("the inbox survives restart and prunes by age"):
              beta.succeed("systemctl stop inbox")
              beta.succeed("sqlite3 /data/inbox/data/mailpit.db 'UPDATE mailbox SET Created = Created - 7200000'")
              beta.succeed("systemctl start inbox")
              wait_registered(beta, "inbox")
              beta.wait_until_succeeds(inbox() + " | jq -e '.total == 6'")

          with subtest("a change of clients and queues reloads kumod"):
              pid = beta.succeed("systemctl show --property=MainPID --value mail.service").strip()
              status, out = submit("billing", "a@extra.example", "extra@customer.example")
              assert status != 0, out
              beta.succeed("/run/booted-system/specialisation/reload/bin/switch-to-configuration test")
              assert beta.succeed("systemctl show --property=MainPID --value mail.service").strip() == pid
              # At once, by the reload rather than kumod's config monitor.
              status, out = submit("billing", "a@extra.example", "extra@customer.example")
              assert status == 0, out
              wait_stored(alpha, "/var/lib/mx", lambda r: r["to"] == ["extra@customer.example"], "the new sender's mail")

          with subtest("native age and count limits remove old mail but keep the newest"):
              beta.wait_until_succeeds(inbox() + " | jq -e '.total == 1 and .messages[0].To[0].Address == \"extra@customer.example\"'", timeout=90)
              for i in range(3):
                  status, out = submit("billing", "a@extra.example", f"limit{i}@customer.example")
                  assert status == 0, out
              beta.wait_until_succeeds(inbox() + " | jq -e '.total == 4'")
              beta.wait_until_succeeds(inbox() + " | jq -e '.total == 2 and all(.messages[]; .To[0].Address | startswith(\"limit\"))'", timeout=90)

          with subtest("the gateway keeps its files in the data directory, and old logs go"):
              beta.succeed("test -d /data/mail/data/spool/data && test -d /data/mail/data/spool/meta")
              beta.succeed("ls /data/mail/data/logs | grep -q .")
              beta.wait_for_unit("mail-tsa.service")
              beta.succeed("test -s /data/tsa/data/tsa.db")
              beta.succeed(inside("curl --fail --silent http://[::1]:8008/get_config_v1/shaping.toml", "mail"))
              # kumod retries TSA every 30 seconds, also after a start before
              # TSA's, and logs each failure.
              beta.wait_until_succeeds("! journalctl -u mail --since=-40s | grep -q 'TSA Error'", timeout=90)
              beta.succeed("idr-kumomta mail queue-summary")
              logs = "/var/lib/private/kumomta-mail/logs"
              status, out = submit("billing", "invoices@example.com", "logs@customer.example")
              assert status == 0, out
              beta.wait_until_succeeds(f"find {logs} -type f -perm -u+w | grep -q .", timeout=30)
              # Old stand-ins for a closed segment and for one that kumod
              # still writes.
              beta.succeed(f"touch -d '40 days ago' {logs}/old {logs}/open && chmod a-w {logs}/old")
              beta.succeed("systemctl start mail-logs.service")
              beta.fail(f"test -e {logs}/old")
              beta.succeed(f"test -e {logs}/open")

          with subtest("the reloaded gateway uses the new selector while old signatures still verify"):
              wait_stored(alpha, "/var/lib/mx", lambda r: r["to"] == ["logs@customer.example"], "mail after rotation")
              alpha.succeed(verify_mail("logs", "s2"), verify_mail("someone", "s1"))

          with subtest("local mode holds earlier mail for a still reachable smart host"):
              alpha.succeed("systemctl stop mx")
              status, out = submit("billing", "invoices@example.com", "pending@held.example")
              assert status == 0, out
              beta.wait_until_succeeds("idr-kumomta mail queue-summary | grep held.example")
              beta.succeed("/run/booted-system/specialisation/local/bin/switch-to-configuration test")
              alpha.succeed("systemctl start mx")
              beta.wait_until_succeeds("grep -l skip_hosts /var/lib/private/billing-events/*.json", timeout=60)
              beta.succeed("idr-kumomta mail queue-summary | grep held.example")
              alpha.fail("grep -l pending@held.example /var/lib/mx/*.json")

          with subtest("Alertmanager sends firing and resolved mail through the gateway"):
              alert = {"labels": {"alertname": "DiskFull", "team": "ops"}}
              for status in ["FIRING", "RESOLVED"]:
                  if status == "RESOLVED":
                      alert["endsAt"] = beta.succeed("date -u +%Y-%m-%dT%H:%M:%S.%NZ").strip()
                  beta.succeed(inside(f"curl -fsS http://127.0.0.1:9093/api/v2/alerts --json '{json.dumps([alert])}'", "alertmanager"))
                  beta.wait_until_succeeds(
                      inbox() + f""" | jq -e 'any(.messages[];
                        .From.Address == "alerts@example.com" and .To[0].Address == "ops@example.com" and
                        (.Subject | startswith("[{status}") and contains("DiskFull")))'""",
                      timeout=30,
                  )
        '';
    });
  };
}
