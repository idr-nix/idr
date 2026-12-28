top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.listmonk = pkgs.testers.runNixOSTest ({
      nodes,
      meshFixture,
      postgresqlFixture,
      autheliaFixture,
      ...
    }: let
      inherit (postgresqlFixture) psk value;
      id = "115700000001";
      sink = "115700000002";
      host = "news.example.test";
      password = "synthetic-news-editor";
      token = meshFixture.secret "listmonk-token";
      news = nodes.alpha.system.services.news;
    in {
      name = "listmonk";
      imports = [
        (lib.modules.importApply ../../postgresql/checks/fixture.nix {inherit top;})
        (lib.modules.importApply ../../authelia/checks/fixture.nix {
          inherit top;
          withMesh = false;
        })
      ];

      defaults = {
        imports = [(lib.modules.importApply ../../telemetry/checks/collector.nix {inherit top;})];
        # The editor can issue this credential only after the first startup.
        systemd.tmpfiles.rules = ["f ${token.path} 0440 root root - pending"];
        system.services.news = {
          imports = [
            top.self.modules.service.listmonk
            nodes.alpha.system.services.orders.idr.postgresql.clients.news.module
          ];
          idr.mesh = {
            inherit id;
            singleton.enable = true;
            peers.${sink}.psk = psk;
          };
          idr.dataDirs.default.path = "/srv/news";
          idr.envoy.gateways.public = {
            id = autheliaFixture.ingressId;
            inherit psk;
            ingress.tlsListeners = ["https"];
          };
          idr.listmonk = {
            postgresqlClient = "news";
            admin = {
              username = "editor";
              password = value password;
            };
            ingress.gateways = ["public"];
            settings = {
              "app.root_url" = "https://${host}";
              "app.from_email" = "news@example.test";
              smtp = [
                {
                  enabled = true;
                  host = "${sink}.mesh";
                  port = 1025;
                  tls_type = "none";
                  auth_protocol = "none";
                  max_conns = 4;
                  idle_timeout = "15s";
                  wait_timeout = "5s";
                  max_msg_retries = 2;
                  msg_retry_delay = "10ms";
                }
              ];
            };
            provision = {
              inherit token;
              username = "manager";
              interval = 3;
              lists.weekly = {
                type = "public";
                optin = "double";
                description = "Events";
              };
              templates.banner.body = ''From the editor: {{ template "content" . }}'';
            };
          };
        };
      };
      nodes.alpha.system.services = {
        orders = {
          imports = [postgresqlFixture.orders];
          idr.postgresql.clients.news = {
            meshId = id;
            inherit psk;
          };
        };
        inbox = {
          imports = [top.self.modules.service.mailpit];
          idr.mesh = {
            id = sink;
            peers.${id} = {
              inherit psk;
              inbound.smtp = {
                proto = "tcp";
                port = 1025;
              };
            };
          };
        };
        ingress = autheliaFixture.ingress [
          news.idr.envoy.gateways.public.module
          autheliaFixture.wildcardSni
          {systemd.service.wantedBy = lib.mkOverride 800 ["multi-user.target"];}
        ];
      };
      nodes.beta.specialisation.revised.configuration.system.services.news.idr.listmonk = {
        settings."app.from_email" = lib.mkForce "editor@example.test";
        provision.lists.weekly.description = lib.mkForce "Events and releases";
      };

      testScript = ''
        ${meshFixture.script}
        ${autheliaFixture.script}
        import re
        import shlex
        from datetime import timedelta

        host = "${host}"
        origin = f"https://{host}"
        editor = "curl -gfsS --max-time 10 --cookie /tmp/editor"
        local = "http://[::1]:9000"
        metrics = "${news.idr.telemetry.metrics.listmonk-provision.file}"

        def login_editor(machine):
            machine.wait_until_succeeds(inside(f"curl -gfsS {local}/health", "news"), timeout=timedelta(minutes=2))
            machine.succeed(inside(f"curl -gfsS -c /tmp/editor -d 'username=editor&password=${password}' {local}/admin/login", "news"))

        def request_api(path, data=None, method="POST"):
            args = "" if data is None else f"-X {method} --json {shlex.quote(json.dumps(data))}"
            return inside(f"{editor} {args} {local}/api/{path}", "news")

        def api(machine, *args):
            return json.loads(machine.succeed(request_api(*args)))["data"]

        def messages(total):
            cmd = inside("curl -gfsS http://[::1]:8025/api/v1/messages", "inbox")
            return json.loads(alpha.wait_until_succeeds(
                cmd + f" | jq -e 'select(.total == {total})'", timeout=timedelta(seconds=30)))["messages"]

        def message(item):
            return json.loads(alpha.succeed(inside(
                f"curl -gfsS http://[::1]:8025/api/v1/message/{item['ID']}", "inbox")))

        def subscriptions(machine):
            rows = api(machine, f"subscribers?list_id={weekly['id']}")["results"]
            return {row["email"]: row["lists"][0]["subscription_status"] for row in rows}

        def send(machine, subject, recipient, sender, count):
            draft = api(machine, "campaigns", {
                "name": subject, "subject": subject, "lists": [weekly["id"]],
                "template_id": banner, "content_type": "html", "body": "Weekly news"
            })
            assert draft["status"] == "draft"
            path = f"campaigns/{draft['id']}"
            api(machine, path + "/status", {"status": "running"}, "PUT")
            machine.wait_until_succeeds(request_api(path) + """ | jq -e '.data | .status == "finished" and .sent == 1'""",
                                        timeout=timedelta(seconds=45))
            item, = (m for m in messages(count) if m["Subject"] == subject)
            assert item["To"][0]["Address"] == recipient and item["From"]["Address"] == sender, item
            mail = message(item)
            assert "From the editor: Weekly news" in mail["HTML"]
            return mail["ListUnsubscribe"]["Links"][0]

        with subtest("an editor authorizes only list and template management"):
            alpha.start()
            alpha.wait_for_unit("idr-etcd-rbac-main.service")
            login_editor(alpha)
            beta.start()
            alpha.wait_for_unit("inbox.service")
            role = api(alpha, "roles/users", {"type": "user", "name": "Provisioner",
                "permissions": ["lists:get_all", "lists:manage_all", "templates:get", "templates:manage"]})
            key = api(alpha, "users", {"username": "manager", "type": "api",
                "user_role_id": role["id"], "status": "enabled"})["password"]
            for machine in (alpha, beta):
                machine.wait_until_succeeds("test -s ${token.path}")
                machine.succeed(f"printf %s {shlex.quote(key)} > ${token.path}")
            beta.wait_for_unit("idr-mesh-netns@news.service")
            beta.fail("systemctl is-active idr-mesh-active@news.target")
            alpha.wait_until_succeeds(f"grep -x 'idr_listmonk_provision_failed 0' {metrics}", timeout=timedelta(minutes=1))
            weekly, = api(alpha, "lists?query=weekly")["results"]
            banner, = (t["id"] for t in api(alpha, "templates") if t["name"] == "banner")
            assert weekly["description"] == "Events"
            assert not messages(0)

        with subtest("only public subscription routes are reachable through the ingress"):
            beta.wait_until_succeeds(
                "curl -fsS --cacert ${autheliaFixture.fixtures}/ca.pem --resolve ${host}:443:[${autheliaFixture.hosts.alpha}] "
                f"{origin}/subscription/form")
            for path in ["/admin/login", "/api/lists", "/health"]:
                assert https(host, path)[0] == 404
            alice, bob = "alice@example.test", "bob@example.test"
            for email in (alice, bob):
                status, _, body = https(host, "/api/public/subscription", data={"email": email, "list_uuids": [weekly["uuid"]]})
                assert status == 200 and json.loads(body)["data"]["has_optin"], body
            invitations = {m["To"][0]["Address"]: message(m)["HTML"] for m in messages(2)}

        def confirm(address):
            link = re.search(r'href="(https://[^"]+/subscription/optin/[^"]+)"', invitations[address])
            assert link and link[1].startswith(origin + "/")
            assert https(host, link[1].removeprefix(origin), options="-d confirm=true")[0] == 200

        with subtest("a campaign reaches only the subscriber who confirmed by email"):
            confirm(alice)
            assert subscriptions(alpha) == {alice: "confirmed", bob: "unconfirmed"}
            leave = send(alpha, "First", alice, "news@example.test", 3)
            assert leave.startswith(origin + "/subscription/")
            assert https(host, leave.removeprefix(origin), options="-d List-Unsubscribe=One-Click")[0] == 200
            confirm(bob)
            assert subscriptions(alpha) == {alice: "unsubscribed", bob: "confirmed"}

        with subtest("the successor updates the list and sender without resubscribing anyone"):
            alpha.succeed("systemctl stop idr-mesh-netns@news.service")
            login_editor(beta)
            invocation = "systemctl show news.service -P InvocationID"
            before = beta.succeed(invocation).strip()
            beta.succeed("/run/booted-system/specialisation/revised/bin/switch-to-configuration test")
            beta.wait_until_succeeds(request_api(f"lists/{weekly['id']}") +
                """ | jq -e '.data.description == "Events and releases"'""", timeout=timedelta(minutes=1))
            beta.wait_until_succeeds(request_api("config") +
                """ | jq -e '.data.from_email == "editor@example.test"'""", timeout=timedelta(minutes=1))
            assert before and beta.succeed(invocation).strip() == before
            assert subscriptions(beta) == {alice: "unsubscribed", bob: "confirmed"}
            send(beta, "Second", bob, "editor@example.test", 4)
      '';
    });
  };
}
