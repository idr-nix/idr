top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    guest = pkgs.pkgsLinux;
    id = "a17e00000001";
    appId = "a17e00000002";
    baseUrl = "http://${appId}.mesh:8081";
    state = "/var/lib/chats";
    # Public test credentials. No requests leave the two guests.
    token = c: "tk_" + lib.concatStrings (lib.replicate 29 c);
    chats = guest.writeText "chats.py" ''
      import json
      import socket
      from http.server import BaseHTTPRequestHandler, HTTPServer
      from pathlib import Path
      from urllib.parse import unquote

      class Server(HTTPServer):
          address_family = socket.AF_INET6

      class Chat(BaseHTTPRequestHandler):
          def receive(self):
              payload = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
              auth = self.headers.get("Authorization")
              tx = None
              if self.path == "/bot123:bot-token/sendMessage":
                  assert self.command == "POST" and not auth and payload["chat_id"] == "-101"
                  name, text = "telegram", payload["text"]
                  status, reply = 200, {"ok": True, "result": {"message_id": 1}}
              elif self.path == "/workflow/send?sig=webhook":
                  assert self.command == "POST" and not auth and payload["type"] == "message"
                  card = payload["attachments"][0]["content"]
                  assert card["type"] == "AdaptiveCard"
                  name, text = "teams", card["body"][0]["inlines"][0]["text"]
                  status, reply = 202, {}
              else:
                  assert self.command == "PUT" and auth == "Bearer matrix-token"
                  room, tx = unquote(self.path).rsplit("/", 1)
                  assert room == "/_matrix/client/v3/rooms/!ops:example.test/send/m.room.message" and tx
                  assert payload["msgtype"] == "m.text"
                  name, text = "matrix", payload["body"]
                  status, reply = 200, {"event_id": "$event"}
                  if Path("busy").exists():
                      status, reply = 429, {"errcode": "M_LIMIT_EXCEEDED", "retry_after_ms": 1000}

              with open("deliveries", "a") as log:
                  print(json.dumps(dict(name=name, text=text, tx=tx, status=status)), file=log)
              self.send_response(status)
              if status == 429:
                  self.send_header("Retry-After", "1")
              self.end_headers()
              if reply:
                  self.wfile.write(json.dumps(reply).encode())

          do_POST = do_PUT = receive

      Server(("::", 8081), Chat).serve_forever()
    '';
  in {
    checks.ntfy = pkgs.testers.runNixOSTest ({
      meshFixture,
      nodes,
      postgresqlFixture,
      ...
    }: let
      inherit (postgresqlFixture) value psk;
      publisher = nodes.alpha.system.services.chats.idr.ntfy-client.publisher;
      local = nodes.beta.system.services.local-notify;
      prepared = lib.elemAt (top.idr-lib.passwordOverlap local.idr.secrets.writer) 1;
    in {
      name = "ntfy";
      imports = [(lib.modules.importApply ../../postgresql/checks/fixture.nix {inherit top;})];

      defaults = {
        imports = [(lib.modules.importApply ../../telemetry/checks/collector.nix {inherit top;})];
        system.services.notify = {config, ...}: {
          imports = [
            top.self.modules.service.ntfy
            nodes.alpha.system.services.orders.idr.postgresql.clients.notify.module
          ];
          idr.mesh = {
            inherit id;
            singleton.enable = true;
          };
          idr.ntfy = {
            postgresql.client = "notify";
            users = {
              publisher = {
                access.backups = "write-only";
                tokens.send = value (token "w");
              };
              relay = {
                access.backups = "read-only";
                tokens.subscribe = value (token "r");
              };
            };
            clients.publisher = {
              meshId = appId;
              inherit psk;
              user = "publisher";
              token = "send";
            };
            relay = {
              token = config.idr.ntfy.users.relay.tokenFiles.subscribe;
              routes = {
                chat = {
                  topic = "backups";
                  telegram = {
                    inherit baseUrl;
                    chatId = "-101";
                    token = value "123:bot-token";
                  };
                };
                board = {
                  topic = "backups";
                  teams = {
                    inherit baseUrl;
                    webhookPath = value "/workflow/send?sig=webhook";
                  };
                };
                ops = {
                  topic = "backups";
                  matrix = {
                    inherit baseUrl;
                    roomId = "!ops:example.test";
                    token = value "matrix-token";
                  };
                };
              };
            };
          };
        };
      };

      nodes.alpha.system.services = {
        orders = {
          imports = [postgresqlFixture.orders];
          idr.postgresql.clients.notify = {
            meshId = id;
            inherit psk;
          };
        };
        chats = {config, ...}: {
          imports = [nodes.alpha.system.services.notify.idr.ntfy.clients.publisher.module];
          idr.mesh = {
            id = appId;
            peers.${id}.inbound.chats = {
              proto = "tcp";
              port = 8081;
            };
            healthChecks.ready.tcp.port = 8081;
          };
          process.argv = [(lib.getExe guest.python3) chats];
          systemd.service.serviceConfig = {
            DynamicUser = true;
            StateDirectory = baseNameOf state;
            WorkingDirectory = state;
            LoadCredential = "token:${config.idr.ntfy-client.publisher.token.path}";
          };
        };
      };

      nodes.beta = {config, ...}: {
        idr.network.namespaces.local-notify = {};
        system.services.local-notify = {config, ...}: {
          imports = [top.self.modules.service.ntfy];
          idr.network.join = "local-notify";
          idr.dataDirs.default.path = "/srv/local-notify";
          idr.secrets.writer = {
            sopsFile = ./fixtures/generated.enc.json;
            key = "password";
            format = "json";
            generate.password.length = 29;
          };
          idr.ntfy = {
            settings.base-url = "https://notify.example.test";
            webPush = {
              email = "ops@example.test";
              key.sopsFile = ./fixtures/webpush.enc.json;
            };
            users.writer = {
              access.backups = "read-write";
              access."true" = "write-only";
              tokens.app = config.idr.secrets.writer;
            };
            users.reader = {
              access."true" = "read-only";
              tokens.inbox = value (token "r");
            };
            clients.alerts = {
              user = "writer";
              token = "app";
            };
          };
        };
        system.services.alerts = let
          notify = config.system.services.local-notify;
        in
          {config, ...}: {
            imports = [top.self.modules.service.alertmanager notify.idr.ntfy.clients.alerts.module];
            idr.network.join = "local-notify";
            idr.ntfy-client.alerts.onChange = "none";
            idr.alertmanager.settings = {
              route = {
                receiver = "ntfy";
                group_by = ["alertname"];
                group_wait = "1s";
                group_interval = "3s";
              };
              receivers = [
                {
                  name = "ntfy";
                  # An unquoted topic would become a boolean in the webhook.
                  webhook_configs = [(config.idr.ntfy-client.alerts.alertmanagerWebhook "true")];
                }
              ];
            };
          };
        specialisation.promote.configuration.system.services.local-notify.idr.secrets.writer.sopsFile =
          lib.mkForce ./fixtures/promoted.enc.json;
      };

      testScript = ''
        ${meshFixture.script}
        import shlex

        metrics = "/run/ntfy-relay-notify/metrics.prom"
        history = "/json?poll=1"
        reader = "${token "r"}"

        def call(key, body=None, *, denied=None, service="chats", topic="backups"):
            address = "${publisher.host}:${toString publisher.port}" if service == "chats" else "[::1]:8080"
            command = "curl -gsS --connect-timeout 2 --max-time 5"
            if key:
                command += f" -H 'Authorization: Bearer {key}'"
            if body:
                command += f" --data {body}"
            if denied:
                command += " -o /dev/null -w '%{http_code}'"
            else:
                command += " --fail"
            command += f" http://{address}/{topic}" + ("" if body else history)
            return inside(command, service) + (f" | grep -qx {denied}" if denied else "")

        def notify(name, status, summaries):
            times = {"endsAt": beta.succeed("date -u +%Y-%m-%dT%H:%M:%S.%NZ").strip()} if status == "resolved" else {}
            alerts = [{"labels": {"alertname": name, "machine": host}, "annotations": {"summary": summary}, **times}
                      for host, summary in summaries.items()]
            beta.succeed(inside("curl -fsS http://127.0.0.1:9093/api/v2/alerts --json " + shlex.quote(json.dumps(alerts)), "alerts"))
            title = f"{status.upper()} {name} ({len(summaries)})"
            inbox = call(reader, service="local-notify", topic="true")
            [notification] = json.loads(beta.wait_until_succeeds(
                inbox + f""" | jq -aecs --arg title '{title}' '[.[] | select(.title == $title)] | select(length > 0)'""",
                timeout=20,
            ))
            return notification["message"]

        def grouped(name, status):
            summaries = {"alpha": 'disk "a": full #1\n{{ .Status }}', "beta": "disk b: full"}
            message = notify(name, status, summaries)
            lines = [f"{status} {host}: {summary}" for host, summary in summaries.items()]
            assert message in ("\n".join(lines), "\n".join(reversed(lines))), message

        def delivered(text, expected=3):
            alpha.wait_until_succeeds(
                f"""jq -se '[.[] | select(.status < 300 and .text == "{text}") | .name] | unique | length == {expected}' ${state}/deliveries""",
                timeout=45,
            )

        def subscribed(machine):
            machine.wait_until_succeeds(f"""test "$(grep -c '^idr_ntfy_relay_connected{{.*}} 1$' {metrics})" = 3""", timeout=90)

        with subtest("only the publisher can post and only subscribers can read"):
            alpha.start()
            alpha.wait_for_unit("idr-etcd-rbac-main.service")
            alpha.wait_for_unit("chats.service")
            subscribed(alpha)
            alpha.wait_until_succeeds(call(reader), timeout=60)
            writer = alpha.succeed(inside("cat /run/credentials/chats.service/token", "chats")).strip()
            assert writer == "${token "w"}"
            alpha.succeed(call(None, "anonymous", denied=403), call(writer, denied=403), call(reader, "forbidden", denied=403))
            first = json.loads(alpha.succeed(call(writer, "first")))
            delivered("first")
            alpha.succeed(inside("curl -fsS http://127.0.0.1:9090/metrics", "notify") +
                          " | grep -E '^ntfy_messages_published_success [1-9]'")

        with subtest("rate limiting on Matrix does not hold up Telegram or Teams"):
            beta.start()
            beta.wait_for_unit("idr-mesh-netns@notify.service")
            beta.fail("systemctl is-active idr-mesh-active@notify.target")
            alpha.succeed("touch ${state}/busy")
            second = json.loads(alpha.succeed(call(writer, "second")))
            delivered("second", 2)
            failed = f"""grep -E '^idr_ntfy_relay_failures_total\\{{route="ops"\\}} [1-9]' {metrics}"""
            alpha.wait_until_succeeds(failed, timeout=30)
            attempts = "jq -s '[.[] | select(.status == 429)] | length' ${state}/deliveries"
            alpha.wait_until_succeeds(f"test $({attempts}) -gt 0", timeout=30)
            third = json.loads(alpha.succeed(call(writer, "third")))
            delivered("third", 2)
            # The receiver logs a request before the relay can commit its cursor.
            saved = f"SELECT count(*) FROM idr_ntfy_relay WHERE position::jsonb->'seen' ? '{third['id']}'"
            alpha.wait_until_succeeds(f'idr-postgresql orders -d notify -XAtq -c "{saved}" | grep -qx 2', timeout=30)

        with subtest("the new owner retries the pending Matrix transaction and keeps the cached messages"):
            alpha.succeed("systemctl stop idr-mesh-netns@notify.service")
            before = int(alpha.succeed(attempts))
            beta.wait_until_succeeds(failed, timeout=60)
            alpha.wait_until_succeeds(f"test $({attempts}) -gt {before}", timeout=45)
            alpha.succeed("rm ${state}/busy")
            delivered("second")
            delivered("third")
            subscribed(beta)
            received = [json.loads(line) for line in alpha.wait_until_succeeds(call(reader), timeout=30).splitlines()]
            assert [m["id"] for m in received] == [first["id"], second["id"], third["id"]], received
            alpha.succeed(call(writer, "fourth"))
            delivered("fourth")
            deliveries = [json.loads(line) for line in alpha.succeed("cat ${state}/deliveries").splitlines()]
            for target in ("telegram", "teams", "matrix"):
                assert [d["text"] for d in deliveries if d["name"] == target and d["status"] < 300] == ["first", "second", "third", "fourth"], deliveries
            retried = {d["tx"] for d in deliveries if d["status"] == 429}
            accepted = {d["tx"] for d in deliveries if d["name"] == "matrix" and d["text"] == "second" and d["status"] == 200}
            assert len(retried) == 1 and retried == accepted, deliveries

        def check_web_push():
            settings = json.loads(beta.succeed(inside("curl -gfsS http://[::1]:8080/v1/config", "local-notify")))
            assert settings["enable_web_push"] and settings["web_push_public_key"] == "${local.idr.ntfy.webPush.key.publicKey}"
            assert "web_push_private_key" not in settings
            beta.succeed("test -s /srv/local-notify/data/webpush.db")

        with subtest("the private SQLite server accepts the prepared token and keeps the old one through promotion"):
            beta.wait_for_unit("local-notify.service")
            beta.fail("test -e /run/idr-mesh-agent/registered/local-notify")
            current = "tk_" + beta.succeed("cat ${local.idr.secrets.writer.path}").strip()
            next_token = "tk_" + beta.succeed("cat ${prepared.path}").strip()
            assert current != next_token
            beta.wait_until_succeeds(call(next_token, service="local-notify"), timeout=30)
            check_web_push()

        with subtest("Alertmanager groups firing and resolved alerts on a private ntfy topic"):
            beta.wait_for_unit("alerts.service")
            scores = beta.succeed("systemd-analyze security --no-pager --threshold=15 alerts.service local-notify.service")
            print([line for line in scores.splitlines() if "exposure level" in line])
            invocation = "systemctl show -P InvocationID alerts.service"
            original = beta.succeed(invocation)
            beta.succeed(call(None, service="local-notify", topic="true", denied=403),
                         call(current, service="local-notify", topic="true", denied=403),
                         call(current, "forbidden", service="local-notify", topic="other", denied=403),
                         call(reader, "forbidden", service="local-notify", topic="true", denied=403))
            grouped("DiskFull", "firing")
            grouped("DiskFull", "resolved")

        with subtest("Alertmanager leaves room for Web Push after JSON escaping"):
            summary = "🔥&" * 500
            message = notify("LongSummary", "firing", {"alpha": summary})
            assert message == ("firing alpha: " + summary)[:450] + "…", message

        with subtest("promotion keeps cached messages and both credentials"):
            beta.succeed(call(current, "stored", service="local-notify"))
            beta.succeed("/run/booted-system/specialisation/promote/bin/switch-to-configuration test", timeout=90)
            assert next_token == "tk_" + beta.succeed("cat ${local.idr.secrets.writer.path}").strip()
            beta.wait_until_succeeds(call(next_token, service="local-notify") + " | grep -F stored", timeout=45)
            beta.succeed(call(current, service="local-notify"))
            check_web_push()

        with subtest("expiry drops the retired token without another deployment"):
            beta.wait_for_unit("idr-secrets-expire.service")
            deadline = json.loads(beta.succeed("cat /run/idr-secrets-expiry.json"))["state"]
            beta.succeed(f"date -s @{deadline // 10**9 + 2}")
            beta.wait_until_succeeds(call(current, denied=401, service="local-notify"), timeout=45)
            beta.succeed(call(next_token, "active", service="local-notify"))
            grouped("AfterPromotion", "firing")
            assert beta.succeed(invocation) == original
      '';
    });
  };
}
