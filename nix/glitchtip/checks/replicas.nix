top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    check = oidc:
      pkgs.testers.runNixOSTest ({
        nodes,
        meshFixture,
        postgresqlFixture,
        autheliaFixture,
        ...
      }: let
        inherit (postgresqlFixture) psk orders;
        inherit (autheliaFixture) ingressId autheliaId fixtures file;
        id = "dddddddddddd";
        db = {
          imports = [orders];
          idr.postgresql.clients.errors = {
            meshId = id;
            inherit psk;
          };
        };
        replica = {config, ...}: {
          imports = [top.self.modules.service.glitchtip nodes.alpha.system.services.orders.idr.postgresql.clients.errors.module];
          idr.mesh.id = id;
          idr.mesh.peers."eeeeeeeeeeee" = lib.mkIf oidc {inherit psk;};
          idr.mesh.peers."bbbbbbbbbbbb" = lib.mkIf (!oidc) {inherit psk;};
          idr.secrets.storage.template = "synthetic-storage-password";
          idr.secrets.admin.template = "admin-synthetic-password";
          idr.envoy.gateways.public = {
            id = ingressId;
            inherit psk;
            ingress = {};
          };
          idr.mesh.peers.${ingressId}.names = ["auth.example.test"];
          idr.glitchtip.secretKeyFallbacks = lib.mkDefault (lib.optional oidc {template = "synthetic-glitchtip-rotated-key";});
          idr.secrets.signing.template = "synthetic-glitchtip-shared-secret";
          idr.secrets.client = file "tester-client-secret";
          idr.glitchtip = {
            settings = {
              GLITCHTIP_DOMAIN = "https://app.example.test";
              ALLOWED_HOSTS = "app.example.test";
              ENABLE_OBSERVABILITY_API = true;
              DATABASE_URL = config.idr.postgresql-client.errors.url;
              GLITCHTIP_ALLOW_PRIVATE_IPS = lib.mkIf oidc true;
              GLITCHTIP_UPTIME_ALLOW_PRIVATE_IPS = lib.mkIf oidc true;
              ALERT_NOTIFICATION_INTERVAL = lib.mkIf oidc 5;
              SECRET_KEY = config.idr.secrets.signing;
              INITIAL_USER_EMAIL = lib.mkIf (!oidc) "alice@example.com";
              INITIAL_USER_PASSWORD = lib.mkIf (!oidc) config.idr.secrets.admin;
              AWS_S3_ENDPOINT_URL = lib.mkIf (!oidc) "http://bbbbbbbbbbbb.mesh:9000";
              AWS_STORAGE_BUCKET_NAME = lib.mkIf (!oidc) "uploads";
              AWS_ACCESS_KEY_ID = lib.mkIf (!oidc) "testaccess";
              AWS_SECRET_ACCESS_KEY = lib.mkIf (!oidc) config.idr.secrets.storage;
            };
            oidc = lib.mkIf oidc {
              issuer = "https://auth.example.test";
              clientId = "errors";
              clientSecret = config.idr.secrets.client;
            };
            provision.organizations.whab = {
              name = "Example Inc.";
              members."alice@example.com" = "owner";
              members."carol@example.com" = lib.mkIf oidc "member";
              teams.ops.members = ["alice@example.com"];
              monitors.web = lib.mkIf oidc {
                monitorType = "GET";
                project = "ang";
                url = "http://eeeeeeeeeeee.mesh:8080/probe";
                interval = 5;
              };
              monitors.retired = lib.mkIf oidc {monitorType = "Heartbeat";};
              projects.ang = {
                name = "Orders service";
                alerts.first = lib.mkIf oidc {
                  quantity = 1;
                  timespanMinutes = 5;
                  alertRecipients = [
                    {
                      recipientType = "webhook";
                      url = "http://eeeeeeeeeeee.mesh:8080/hook";
                    }
                  ];
                };
                id = 1001;
                teams = ["ops"];
                keys.live.publicKey = "12345678123456781234567812345678";
              };
            };
          };
        };
      in {
        imports = [
          (lib.modules.importApply ../../postgresql/checks/fixture.nix {inherit top;})
          ({
            lib,
            config,
            meshFixture,
            ...
          }:
            (import ../../authelia/checks/fixture.nix {inherit top;} {inherit lib config meshFixture;}) // {imports = [];})
        ];
        name =
          if oidc
          then "glitchtip-oidc"
          else "glitchtip-ha";
        defaults = {security.pki.certificateFiles = ["${fixtures}/ca.pem"];};
        nodes.alpha = {
          specialisation.updated.configuration = lib.mkIf oidc {
            system.services.errors = {config, ...}: {
              idr.secrets.replacement.template = "synthetic-glitchtip-rotated-key";
              idr.glitchtip = {
                settings.SECRET_KEY = lib.mkForce config.idr.secrets.replacement;
                secretKeyFallbacks = [config.idr.secrets.signing];
                provision.organizations.whab = {
                  members = lib.mkForce {
                    "bob@example.com" = "owner";
                    "carol@example.com" = "member";
                  };
                  teams.ops.members = lib.mkForce ["bob@example.com"];
                  monitors = lib.mkForce {
                    web = {
                      monitorType = "Heartbeat";
                      project = "ang";
                    };
                  };
                  projects.ang = {
                    keys.live.publicKey = lib.mkForce "98765432987654329876543298765432";
                    alerts = lib.mkForce {};
                  };
                };
              };
            };
          };
          system.services.receiver = lib.mkIf oidc {
            imports = [top.self.modules.service.mesh];
            idr.mesh.id = "eeeeeeeeeeee";
            idr.mesh.peers.${id} = {
              inherit psk;
              inbound.http = {
                proto = "tcp";
                port = 8080;
              };
            };
            systemd.service.serviceConfig.DynamicUser = true;
            process.argv = [
              (lib.getExe pkgs.python3)
              (pkgs.writeText "receiver.py" ''
                import http.server
                import socket
                class Server(http.server.HTTPServer):
                    address_family = socket.AF_INET6
                class Handler(http.server.BaseHTTPRequestHandler):
                    def do_GET(self):
                        self.send_response(200)
                        self.end_headers()
                    def do_POST(self):
                        self.rfile.read(int(self.headers["Content-Length"]))
                        self.do_GET()
                Server(("::",8080),Handler).serve_forever()
              '')
            ];
          };
          system.services.objects = lib.mkIf (!oidc) {
            imports = [top.self.modules.service.mesh];
            idr.mesh.id = "bbbbbbbbbbbb";
            idr.mesh.peers.${id} = {
              inherit psk;
              inbound.http = {
                proto = "tcp";
                port = 9000;
              };
            };
            process.argv = [(lib.getExe pkgs.rustfs) "--address" "[::]:9000" "/var/lib/test-s3"];
            systemd.service = {
              environment = {
                RUSTFS_ACCESS_KEY = "testaccess";
                RUSTFS_SECRET_KEY = "synthetic-storage-password";
                RUSTFS_CONSOLE_ENABLE = "false";
                RUSTFS_OBS_LOG_DIRECTORY = "/var/lib/test-s3/logs";
              };
              serviceConfig = {
                DynamicUser = true;
                StateDirectory = "test-s3";
              };
            };
          };
          system.services.orders = db;
          system.services.errors = replica;
          system.services.ingress = autheliaFixture.ingress ([
              nodes.beta.system.services.errors.idr.envoy.gateways.public.module
              {
                idr.mesh.peers.${id}.inbound.https = {
                  proto = "tcp";
                  port = 443;
                };
              }
            ]
            ++ lib.optional oidc nodes.beta.system.services.auth.idr.envoy.gateways.public.module);
        };
        nodes.beta = {
          system.services.orders = db;
          system.services.errors = replica;
          system.services.auth = lib.mkIf oidc ({config, ...}: {
            imports = [top.self.modules.service.authelia autheliaFixture.examples.oidc];
            idr.mesh.id = autheliaId;
            idr.envoy.gateways.public = {
              id = ingressId;
              inherit psk;
              ingress = {};
            };
            idr.authelia.users.bob.email = lib.mkForce "bob@example.com";
            idr.authelia.users.carol.email = lib.mkForce "carol@example.com";
            idr.authelia.users.alice.email = lib.mkForce "alice@example.com";
            idr.secrets.digest = file "tester-client-digest";
            idr.authelia.settings.identity_providers.oidc.clients = [
              (nodes.alpha.system.services.errors.idr.glitchtip.oidc.autheliaClient
                // {
                  client_secret = config.idr.secrets.digest;
                  authorization_policy = "one_factor";
                  consent_mode = "implicit";
                })
            ];
          });
        };
        testScript =
          meshFixture.script
          + autheliaFixture.script
          + postgresqlFixture.script
          + ''
            start_all()
            alpha.wait_for_unit("orders-store.service")
            alpha.succeed("systemctl start ingress.service")
            ready = "jq -e .ready /run/idr-mesh-readiness/errors/status.json"
            for vm in (alpha,beta):
                vm.wait_until_succeeds(ready,timeout=210)
            host = "app.example.test"
            endpoint = "https://" + host
            def csrf(user="alice"):
                token = beta.succeed(f"grep csrftoken /tmp/{user} | cut -f7").strip()
                return f"-H 'Origin: {endpoint}' -H 'X-CSRFToken: {token}'"
            curl = "curl -fsS --max-time 5 --cacert ${fixtures}/ca.pem --resolve app.example.test:443:[${autheliaFixture.hosts.alpha}] "
            beta.wait_until_succeeds(curl + endpoint + "/api/settings/")
            alpha.succeed(inside("curl -fsS 'http://[::1]:8000/metrics' | grep '^# HELP'", "errors"))
            assert https(host, "/metrics")[0] == 404
            key = "${nodes.alpha.system.services.errors.idr.glitchtip.provision.organizations.whab.projects.ang.keys.live.dsn}".split("//")[1].split("@")[0]
            url = endpoint + "/api/1001/envelope/?sentry_version=7&sentry_key=" + key
            def ingest(message):
                event = {"event_id":__import__("uuid").uuid4().hex,"message":message,"platform":"python"}
                envelope = "{}\\n" + json.dumps({"type":"event"}) + "\\n" + json.dumps(event)
                return f"printf '%b' '{envelope}' | {curl} --data-binary @- '{url}'"
            alpha.wait_until_succeeds(client("errors","select count(*) from projects_projectkey") + " | grep -x 1",timeout=90)
            beta.succeed(ingest("first"))
          ''
          + (
            if oidc
            then
              builtins.readFile ./login.py
              + ''
                portal_ready(protected=False)
                assert oidc_login("alice")[0] == 200
                org = json.loads(https(host,"/api/0/organizations/whab/","alice")[2])
                assert org["name"] == "Example Inc."
                assert [(p["slug"], p["name"]) for p in org["projects"]] == [("ang", "Orders service")]
                alpha.wait_until_succeeds("journalctl -u receiver -o cat | grep 'GET /probe '")
                alpha.wait_until_succeeds("journalctl -u receiver -o cat | grep 'POST /hook '")
                assert oidc_login("bob")[0] in (401,403)
                assert oidc_login("carol")[0] == 200
                email = {"email":"carol.alt@example.com"}
                headers = csrf("carol")
                account = "/_allauth/browser/v1/account/email"
                assert https(host,account,"carol",headers,email)[0] == 403
                for method in ("POST", "PUT", "DELETE"):
                    assert https(host,"/api/0/users/me/emails/","carol",headers+" -X "+method,email)[0] == 403
                # A secondary address from before OIDC exists and must not take over.
                alpha.succeed(client("errors", "insert into account_emailaddress (email, user_id, verified, \"primary\") select 'carol.alt@example.com', id, true, false from users_user where email = 'carol@example.com'"))
                assert https(host,account,"carol",headers+" -X PATCH",dict(email,primary=True))[0] == 403
                assert json.loads(https(host,"/api/0/users/me/","carol")[2])["email"] == "carol@example.com"
                teams_url = "/api/0/organizations/whab/teams/"
                assert json.loads(https(host,teams_url,"alice")[2])[0]["isMember"]
                # A manual rename must not block revocation or replace the project.
                sql = "update projects_project set slug='renamed' where id=1001 returning slug"
                assert "renamed" in alpha.succeed(client("errors", sql))
                # Hold GlitchTip's initialization lock, as a replica that migrates does.
                initializer = "from pg_stat_activity where wait_event = 'PgSleep'"
                beta.succeed("(" + client("errors", "select pg_advisory_xact_lock(6553634917364001); select pg_sleep(600)") + " >/dev/null 2>&1 &)")
                beta.wait_until_succeeds(client("errors", "select pid " + initializer) + " | grep .", timeout=30)
                # The replica starts and waits for the lock without serving.
                def started_unready(previous):
                    current = alpha.succeed("systemctl show errors -P InvocationID")
                    assert current != previous
                    alpha.succeed("test $(systemctl show errors -P SubState) = running")
                    alpha.succeed("jq -e '.ready == false' /run/idr-mesh-readiness/errors/status.json")
                    return current
                before = alpha.succeed("systemctl show errors -P InvocationID")
                alpha.succeed("systemctl restart errors.service", timeout=120)
                before = started_unready(before)
                # Only alpha gets the new declaration. Beta must not undo its changes.
                alpha.succeed("/run/booted-system/specialisation/updated/bin/switch-to-configuration test", timeout=120)
                started_unready(before)
                assert beta.succeed(client("errors", "select pg_cancel_backend(pid) " + initializer)).strip() == "t"
                alpha.wait_until_succeeds(ready, timeout=210)
                replacement = "98765432987654329876543298765432"
                alpha.wait_until_succeeds(client("errors", "select public_key from projects_projectkey") + " | tr -d '-' | grep -x " + replacement, timeout=90)
                assert https(host,teams_url,"alice")[0] in (401,403)
                assert https(host,"/api/0/users/me/","carol")[0] == 200
                beta.fail(ingest("revoked"))
                beta.succeed(ingest("replacement").replace(key,replacement))
                assert oidc_login("bob")[0] == 200
                team = json.loads(https(host,teams_url,"bob")[2])[0]
                assert team["isMember"] and team["projects"][0]["slug"] == "ang"
                monitors = json.loads(https(host,"/api/0/organizations/whab/monitors/","bob")[2])
                assert len(monitors) == 1 and monitors[0]["name"] == "web"
                heartbeat = monitors[0]["heartbeatEndpoint"]
                assert heartbeat.startswith(endpoint + "/api/0/organizations/whab/")
                beta.succeed(curl + "-X POST " + heartbeat)
                beta.wait_until_succeeds(curl+"-b /tmp/bob "+endpoint+"/api/0/organizations/whab/issues/ | grep first")
              ''
            else ''
              alpha.wait_until_succeeds(inside("curl -fsS --aws-sigv4 aws:amz:us-east-1:s3 --user testaccess:synthetic-storage-password -X PUT 'http://[::1]:9000/uploads'", "objects"))
              https(host,"/_allauth/browser/v1/auth/session","alice")
              assert https(host,"/_allauth/browser/v1/auth/login","alice",csrf(),{"email":"alice@example.com","password":"admin-synthetic-password"})[0]==200
              issues = curl + "-b /tmp/alice " + endpoint + "/api/0/organizations/whab/issues/"
              beta.wait_until_succeeds(issues + " | grep first")
              root = "/api/0/organizations/whab/"
              assert https(host,root+"releases/","alice",csrf(),{"version":"lol","projects":["ang"]})[0] in (200,201)
              checksum = "e56191dcd7d54035f26f7dec999de2b1e4f10129"
              beta.succeed(f"gzip -c ${pkgs.glitchtip.src}/apps/files/tests/test_zip/{checksum} >/tmp/bundle.gz")
              # Pin the upload to beta and make only alpha available for assembly.
              beta.succeed("nsenter --net=/run/idr-mesh-netns/errors/namespace curl -fsS -H 'Host: app.example.test' -H 'X-Forwarded-Proto: https' " + csrf() + " -H \"Cookie: $(awk '/sessionid|csrftoken/ {printf \"%s=%s; \",$6,$7}' /tmp/alice)\" " + f"-F file_gzip=@/tmp/bundle.gz\\;filename={checksum} http://[::1]:8000{root}chunk-upload/")
              beta.succeed("systemctl stop errors.service")
              beta.wait_until_succeeds(issues + " | grep first")
              assert https(host,root+"releases/lol/assemble/","alice",csrf(),{"checksum":checksum,"chunks":[checksum]})[0]==200
              beta.wait_until_succeeds(curl+"-b /tmp/alice "+endpoint+root+"releases/lol/files/ | grep runtime")
              beta.succeed(ingest("second"))
              beta.wait_until_succeeds(issues + " | grep second")
              beta.succeed("systemctl start errors.service")
              original = alpha.succeed("systemctl show errors -p InvocationID --value")
              alpha.succeed("systemctl restart --no-block errors.service")
              for _ in range(500):
                  beta.succeed(issues+" | grep first")
                  if alpha.succeed("systemctl show errors -p InvocationID --value") != original:
                      break
              else:
                  raise Exception("replica did not restart")
              alpha.wait_until_succeeds(ready, timeout=210)
              assert "Granian shutdown completed" in journal(alpha,"errors")
              assert https(host,"/api/0/users/me/","alice")[0] == 200
              primary = alpha if patroni(alpha,"/patroni")["role"]=="primary" else beta
              primary.succeed("systemctl stop orders.service")
              beta.wait_until_succeeds(issues+" | grep second", timeout=90)
              beta.wait_until_succeeds(ingest("after-promotion"),timeout=60)
              beta.wait_until_succeeds(issues+" | grep after-promotion",timeout=60)
            ''
          );
      });
  in {
    checks.glitchtip-ha = check false;
    checks.glitchtip-oidc = check true;
  };
}
