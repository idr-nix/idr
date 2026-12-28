top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.goalert = pkgs.testers.runNixOSTest ({
      meshFixture,
      nodes,
      postgresqlFixture,
      ...
    }: let
      inherit (postgresqlFixture) value psk;
      id = "6a0e00000001";
      sender = "6a0e00000002";
      receiver = "http://${sender}.mesh:9095";
      publicUrl = "http://pager.example.test";
      password = "synthetic-pager-admin";
      pager = nodes.alpha.system.services.pager;
      url = nodes.alpha.system.services.pages.idr.goalert-alertmanager.metrics.endpoint;
      step = name: delayMinutes: {
        inherit delayMinutes;
        actions = [
          {
            type = "builtin-webhook";
            args.webhook_url = "${receiver}/${name}";
          }
        ];
      };
      phones = pkgs.pkgsLinux.writeText "pages.py" ''
        import json
        import socket
        from http.server import BaseHTTPRequestHandler, HTTPServer

        class Server(HTTPServer):
            address_family = socket.AF_INET6

        class Phone(BaseHTTPRequestHandler):
            def do_POST(self):
                data = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
                with open("events", "a") as events:
                    print(json.dumps(dict(data, recipient=self.path)), file=events)
                self.send_response(204)
                self.end_headers()

        Server(("::", 9095), Phone).serve_forever()
      '';
    in {
      name = "goalert";
      imports = [(lib.modules.importApply ../../postgresql/checks/fixture.nix {inherit top;})];

      defaults = {
        imports = [(lib.modules.importApply ../../telemetry/checks/collector.nix {inherit top;})];
        system.services.pager = {config, ...}: {
          imports = [
            top.self.modules.service.goalert
            nodes.alpha.system.services.orders.idr.postgresql.clients.pager.module
          ];
          idr.mesh = {
            inherit id;
            singleton.enable = true;
          };
          # The first administrator issues this key after GoAlert has initialized.
          idr.secrets.operator = value "pending";
          idr.goalert = {
            inherit publicUrl;
            postgresql.client = "pager";
            dataEncryptionKey = value "synthetic-goalert-database-key";
            admin = {
              user = "admin";
              email = "admin@example.test";
              password = value password;
            };
            settings.Webhook = {
              Enable = true;
              AllowedURLs = [receiver];
            };
            alertmanagers.metrics = {
              meshId = sender;
              inherit psk;
            };
            provision = {
              apiKey = config.idr.secrets.operator;
              interval = 2;
              services.checkout = {
                description = "Checkout API";
                escalationPolicy = "ops";
              };
              escalationPolicies.ops = {
                repeat = 0;
                steps = [(step "primary" 1) (step "backup" 10)];
              };
            };
          };
        };
      };

      nodes.alpha.system.services = {
        orders = {
          imports = [postgresqlFixture.orders];
          idr.postgresql = {
            clients.pager = {
              meshId = id;
              inherit psk;
            };
            databases.pager.extensions = ["pgcrypto"];
          };
        };
        pages = {
          imports = [pager.idr.goalert.alertmanagers.metrics.module];
          idr.mesh = {
            id = sender;
            peers.${id}.inbound.pages = {
              proto = "tcp";
              port = 9095;
            };
            healthChecks.ready.tcp.port = 9095;
          };
          process.argv = [(lib.getExe pkgs.pkgsLinux.python3) phones];
          systemd.service.serviceConfig = {
            DynamicUser = true;
            StateDirectory = "pages";
            WorkingDirectory = "/var/lib/pages";
          };
        };
      };

      testScript = ''
        ${meshFixture.script}
        import shlex
        from datetime import timedelta

        server = "http://[::1]:8081"
        curl = "curl -gfsS --max-time 8 --referer ${publicUrl}/"
        webhook = "${url}"
        events = "/var/lib/pages/events"
        startup = timedelta(seconds=${toString pager.idr.mesh.singleton.healthTimeoutSeconds})

        def request_graphql(query, **variables):
            payload = json.dumps({"query": query, "variables": variables})
            return inside(f"{curl} --cookie goalert_session.2={session} --json {shlex.quote(payload)} {server}/api/graphql", "pager")

        def graphql(machine, query, **variables):
            result = json.loads(machine.succeed(request_graphql(query, **variables)))
            assert not result.get("errors"), result
            return result["data"]

        def send(summary, status="firing"):
            payload = json.dumps({"status": status, "commonAnnotations": {"summary": summary},
                                  "alerts": [{"status": status, "labels": {"alertname": summary}}]})
            command = f"curl -fsS --max-time 5 -H 'Authorization: Bearer {key}' --json {shlex.quote(payload)} {webhook}"
            alpha.succeed(inside(command, "pages"))

        def delivered(recipient, summary):
            selector = f'[.[] | select(.recipient == "/{recipient}" and .Type == "Alert" and .Summary == "{summary}")][0].AlertID'
            return int(alpha.wait_until_succeeds(f"jq -ser {shlex.quote(selector)} {events}", timeout=timedelta(seconds=90)))

        def states(machine):
            records = graphql(machine, "{ alerts { nodes { alertID status } } }")["alerts"]["nodes"]
            return {row["alertID"]: row["status"] for row in records}

        def active():
            check = "systemctl is-active --quiet idr-mesh-active@pager.target && jq -e .ready /run/idr-mesh-readiness/pager/status.json"
            return [m for m in (alpha, beta) if m.execute(check)[0] == 0]

        with subtest("the first owner configures the webhook, service and escalation policy"):
            start_all()
            alpha.wait_for_unit("idr-etcd-rbac-main.service")
            alpha.wait_for_unit("pages.service")
            retry(lambda _: len(active()) == 1, timeout=startup)
            owner, = active()
            standby = beta if owner == alpha else alpha
            standby.wait_for_unit("idr-mesh-netns@pager.service")
            standby.fail("systemctl is-active idr-mesh-active@pager.target")
            login = f"{curl} -d 'username=admin&password=${password}' {server}/api/v2/identity/providers/basic?noRedirect=1"
            session = owner.succeed(inside(login, "pager")).strip()
            config = request_graphql("{ config { id value } }")
            owner.wait_until_succeeds(config + """ | jq -e '.data.config[] | select(.id == "Webhook.Enable" and .value == "true")'""")
            expires = owner.succeed("date -u -d '+1 hour' +%FT%TZ").strip()
            api_key = graphql(owner, """
                mutation($end: ISOTimestamp!, $doc: String!) {
                  createGQLAPIKey(input: {name:"idr", description:"Provision checkout", role:user,
                    expiresAt:$end, query:$doc}) { token }
                }
            """, end=expires, doc=${builtins.toJSON pager.idr.goalert.provisionQuery})["createGQLAPIKey"]["token"]
            key_path = "${pager.idr.secrets.operator.path}"
            for machine in (alpha, beta):
                machine.wait_until_succeeds(f"test -s {key_path}")
                machine.succeed(f"printf %s {shlex.quote(api_key)} > {key_path}")
            services = request_graphql("{ services { nodes { name id } } }")
            service = owner.wait_until_succeeds(
                services + """ | jq -er '.data.services.nodes[] | select(.name == "checkout").id'""", timeout=timedelta(minutes=1)
            ).strip()
            key = graphql(owner, """
                mutation($id: ID!) {
                  createIntegrationKey(input: {name:"metrics", type:prometheusAlertmanager, serviceID:$id}) { id }
                }
            """, id=service)["createIntegrationKey"]["id"]

        with subtest("the Alertmanager grant exposes only the authenticated receiver"):
            origin = webhook.split("/api/")[0]
            status = "curl -sS --max-time 4 -o /dev/null -w '%{http_code}'"
            alpha.wait_until_succeeds(inside(f"{status} {origin}/api/graphql", "pages") + " | grep -qx 404")
            alpha.succeed(inside(f"{status} -X POST {webhook}", "pages") + " | grep -qx 401")
            send("QueueSlow")
            first = delivered("primary", "QueueSlow")
            graphql(owner, "mutation($id:Int!) { updateAlerts(input:{alertIDs:[$id], newStatus:StatusAcknowledged}) { status } }", id=first)
            send("DatabaseDown")
            second = delivered("primary", "DatabaseDown")
            expected = {first: "StatusAcknowledged", second: "StatusUnacknowledged"}
            assert states(owner) == expected

        with subtest("the successor escalates only the unacknowledged incident"):
            owner.succeed("systemctl stop idr-mesh-netns@pager.service")
            alpha.succeed(f"""jq -se 'all(.[]; .recipient != "/backup")' {events}""")
            metrics = inside("curl -gfsS http://[::1]:2112/metrics", "pager")
            standby.wait_until_succeeds(metrics + " | grep -E '^goalert_engine_cycle_total [1-9]' >/dev/null", timeout=startup)
            assert delivered("backup", "DatabaseDown") == second
            assert states(standby) == expected

        with subtest("the new owner reconciles a manual change on the same service"):
            changed = graphql(standby, """
                mutation($id:ID!) { updateService(input:{id:$id,description:"Manual edit"}) }
            """, id=service)
            assert changed["updateService"]
            details = request_graphql("query($id:ID!) { service(id:$id) { description } }", id=service)
            standby.wait_until_succeeds(details + """ | jq -e '.data.service.description == "Checkout API"'""", timeout=timedelta(seconds=30))

        with subtest("the same sender and key close both original incidents"):
            send("QueueSlow", "resolved")
            send("DatabaseDown", "resolved")
            assert states(standby) == {first: "StatusClosed", second: "StatusClosed"}
            pages = [json.loads(line) for line in alpha.succeed(f"cat {events}").splitlines()]
            assert [p["AlertID"] for p in pages if p["recipient"] == "/backup" and p["Type"] == "Alert"] == [second], pages
      '';
    });
  };
}
