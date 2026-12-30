top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.forgejo = pkgs.testers.runNixOSTest ({
      autheliaFixture,
      meshFixture,
      ...
    }: let
      inherit (autheliaFixture) file psk ingressId autheliaId fixtures hosts;
      id = "777777777777";
      # A public address routed only on the test LAN.
      origin = "93.184.216.34";
      public = {
        id = ingressId;
        inherit psk;
        ingress = {};
      };
      staff = name: {
        firstName = name;
        lastName = "Test";
        mail = "${name}@example.test";
        groups = ["staff"];
      };
      bob = staff "bob";
      forge = removed: {config, ...}: {
        imports = [(lib.modules.importApply ../service-module.nix (top // {idr-lib = top.idr-lib // {team = lib.optionalAttrs (!removed) {inherit bob;};};}))];
        idr.mesh = {
          inherit id;
          peers.${ingressId}.names = ["auth.example.test"];
        };
        idr.envoy.gateways.public =
          public
          // {
            egress = {
              listeners = [];
              forwardProxy = {
                allowPublic = true;
                allowHttp = true;
                tls = false;
              };
            };
          };
        idr.secrets.bot = file "storage-key";
        idr.secrets.client = file (
          if removed
          then "tester-client-secret"
          else "agentgateway-client-secret"
        );
        idr.forgejo = {
          ingress.gateways = ["public"];
          ssh.gateways = ["public"];
          egress.gateway = "public";
          egress.webhookGateway = "public";
          settings = {
            server = {
              ROOT_URL = "https://git.example.test/";
              START_SSH_SERVER = true;
              SSH_PORT = 2223;
              BUILTIN_SSH_SERVER_USER = "git";
            };
            migrations.ALLOW_UNENCRYPTED = true;
            service = {
              ENABLE_INTERNAL_SIGNIN = false;
              ENABLE_BASIC_AUTHENTICATION = false;
              ALLOW_ONLY_EXTERNAL_REGISTRATION = true;
              REQUIRE_EXTERNAL_REGISTRATION_PASSWORD = false;
            };
            oauth2_client = {
              ENABLE_AUTO_REGISTRATION = true;
              ACCOUNT_LINKING = "disabled";
              USERNAME = "preferred_username";
            };
          };
          authSources.login = {
            type = "oauth";
            settings = {
              provider = "openidConnect";
              key = "forgejo";
              secret = config.idr.secrets.client;
              auto-discover-url = "https://auth.example.test/.well-known/openid-configuration";
              admin-group = lib.optional (!removed) "staff";
              scopes = ["openid" "email" "profile" "groups"];
            };
          };
          users.builder = {
            settings.email = "builder@example.test";
            password = config.idr.secrets.bot;
            repositories.tools.create.auto_init = true;
          };
          users.retiring = lib.mkIf (!removed) {
            settings.email = "retiring@example.test";
            password = config.idr.secrets.bot;
          };
          organizations.acme = {
            repositories.site = {
              settings.private = true;
              branchProtections = {
                nightly = {
                  enable_push = true;
                  enable_push_whitelist = !removed;
                  push_whitelist_deploy_keys = lib.mkIf (!removed) true;
                  push_whitelist_usernames = ["IDR-ADMIN" "idr-admin"];
                  push_whitelist_teams = ["owners" "OWNERS"];
                  merge_whitelist_usernames = ["IDR-ADMIN"];
                  merge_whitelist_teams = ["owners"];
                  approvals_whitelist_username = ["IDR-ADMIN"];
                  approvals_whitelist_teams = ["owners"];
                  status_check_contexts =
                    if removed
                    then ["CI"]
                    else ["ci"];
                };
                "release/*" = {
                  enable_push = removed;
                  enable_push_whitelist = lib.mkIf removed true;
                  push_whitelist_teams = ["owners"];
                  apply_to_admins = true;
                  required_approvals =
                    if removed
                    then 2
                    else 1;
                  enable_status_check = true;
                  status_check_contexts = ["ci"];
                };
                staging =
                  if removed
                  then null
                  else {};
              };
            };
            repositories.extra.settings.private = true;
            teams.writers = {
              members.groups = ["staff"];
              repositories = ["site"];
              create.units_map."repo.code" = "write";
              settings.permission =
                if removed
                then "read"
                else "write";
            };
            teams.maintainers = {
              members.users = lib.optional (!removed) "builder";
              repositories = lib.optional removed "site";
              create.includes_all_repositories = false;
              settings =
                if removed
                then {units_map."repo.code" = "admin";}
                else {
                  permission = "admin";
                  includes_all_repositories = true;
                };
            };
            teams.release = lib.mkIf (!removed) {
              members.groups = ["staff"];
              members.users = ["builder"];
              repositories = ["extra"];
              settings.units_map."repo.code" = "read";
            };
          };
        };
      };
    in {
      imports = [(lib.modules.importApply ../../authelia/checks/fixture.nix {inherit top;})];
      name = "forgejo";
      nodes.alpha = {nodes, ...}: {
        networking.hosts.${origin} = ["origin.example.test"];
        networking.interfaces.eth1.ipv4.routes = [
          {
            address = origin;
            prefixLength = 32;
            via = meshFixture.instances.beta.address;
          }
        ];
        system.services.directory = {
          imports = [top.self.modules.service.ldap];
          idr.mesh.id = "cccccccccccc";
          idr.ldap = {
            domain = "example.test";
            clients.authelia = {
              meshId = autheliaId;
              inherit psk;
              passwords = [{exec = "printf authelia-ldap-password";}];
            };
            users = lib.genAttrs ["bob" "carol"] (name:
              staff name
              // {
                passwordHashes = [{exec = "printf %s '$6$authelia-bob$O9fUsb6/sl5VByeWzDQM3t.K.lEorx7F1Ei37QcU4Lt3xmk0aV9UBRyHfO0LIW/MOA/5H0Q3MpjkOCzgEHdoG/'";}];
              });
          };
        };
        system.services.ingress = autheliaFixture.ingress [
          nodes.beta.system.services.auth.idr.envoy.gateways.public.module
          nodes.beta.system.services.forge.idr.envoy.gateways.public.module
          {
            idr.forwardProxy.enable = true;
            idr.mesh.peers.${id}.inbound.https = {
              proto = "tcp";
              port = 443;
            };
            idr.network.links.physical.publish.ssh = {
              proto = "tcp";
              sources = top.idr-lib.allNetworks;
              port = 2223;
            };
          }
        ];
      };
      nodes.beta = {nodes, ...}: {
        virtualisation.memorySize = lib.mkForce 2048;
        environment.systemPackages = [pkgs.git pkgs.openssh];
        networking.interfaces.eth1.ipv4.addresses = [
          {
            address = origin;
            prefixLength = 32;
          }
        ];
        networking.firewall.allowedTCPPorts = [80];
        services.nginx = {
          enable = true;
          virtualHosts.origin.locations."= /push".return = "204";
          appendHttpConfig = "access_log /var/log/nginx/hooks.log;";
        };
        security.pki.certificateFiles = ["${fixtures}/ca.pem"];
        networking.hosts.${hosts.alpha} = ["git.example.test"];
        system.services.auth = {config, ...}: {
          imports = [top.self.modules.service.authelia nodes.alpha.system.services.directory.idr.ldap.clients.authelia.module autheliaFixture.examples.ldap];
          idr.mesh.id = autheliaId;
          idr.envoy.gateways.public = public;
          idr.secrets.digest = file "agentgateway-client-digest";
          idr.secrets.jwk = file "oidc-jwk.pem";
          idr.authelia = {
            secrets."identity_providers.oidc.hmac_secret" = file "oidc-hmac";
            settings.authentication_backend.password_change.disable = lib.mkForce true;
            settings.identity_providers.oidc = {
              jwks = [
                {
                  key_id = "main";
                  key = config.idr.secrets.jwk;
                }
              ];
              clients = [
                {
                  client_id = "forgejo";
                  client_secret = config.idr.secrets.digest;
                  authorization_policy = "one_factor";
                  redirect_uris = ["https://git.example.test/user/oauth2/login/callback"];
                  scopes = ["openid" "profile" "email" "groups"];
                  consent_mode = "implicit";
                  token_endpoint_auth_method = "client_secret_basic";
                }
              ];
            };
          };
        };
        system.services.forge = forge false;
        systemd.services."idr-mesh-declare@".unitConfig.ConditionPathExists = "/run/allow-declarations";
        specialisation.partial.configuration.system.services.forge = {config, ...}: {
          idr.forgejo = {
            users.temporary = {
              password = config.idr.secrets.bot;
              settings.email = "temporary@example.test";
            };
            organizations.acme.teams = {
              build = {
                members.users = ["temporary"];
                repositories = ["site"];
                settings.units_map."repo.code" = "write";
              };
              deploy = {
                repositories = ["absent"];
                settings.units_map."repo.code" = "read";
              };
            };
          };
        };
        specialisation.removed.configuration = {
          system.services.forge = lib.mkForce (forge true);
          system.services.auth.idr.secrets.digest = lib.mkForce (file "tester-client-digest");
        };
      };
      testScript =
        meshFixture.script
        + autheliaFixture.script
        + ''
          import re, urllib.parse
          start_all()
          alpha.wait_for_unit("idr-etcd-rbac-main.service")
          alpha.succeed("systemctl start ingress")
          portal_ready(protected=False)
          applied = "grep -q '^idr_forgejo_apply_failing 0' /run/forgejo-forge/apply.prom"
          def publish():
              beta.succeed("touch /run/allow-declarations", "systemctl start idr-mesh-declare@forge")
          with subtest("the first signup cannot precede the provisioning administrator"):
              beta.wait_until_succeeds("journalctl -u forge | grep -q 'declaration is not current'",timeout=60)
              beta.fail("test -f /var/lib/private/forgejo-forge/admin.token")
              beta.fail(inside("curl -sS http://127.0.0.1:3000/api/healthz", "forge"))
              publish()
          beta.wait_until_succeeds(applied, timeout=100)
          auth = "Authorization: token $(cat /var/lib/private/forgejo-forge/admin.token)"
          def wait_for_forge():
              # The mesh advertises the instance after the health probe passes.
              retry(lambda _: https("git.example.test","/api/v1/version")[0] == 200,timeout_seconds=45)
          wait_for_forge()
          def api(path, flags=""):
              return beta.succeed(f'echo "{auth}" | ' + inside("curl -fsS -H @- " + flags + " http://127.0.0.1:3000/api/v1/" + path, "forge"))
          def redirect():
              match = re.search(r"^location: (\S+)",raw_headers,re.I | re.M)
              assert match, raw_headers
              url = match.group(1)
              return urllib.parse.urlsplit(url)._replace(scheme="",netloc="").geturl()
          def sign_in(name):
              assert login(name,name,"bob-ldap-password")[0] == 200
              assert https("git.example.test","/user/oauth2/login",name)[0] in (302,303,307)
              assert https("auth.example.test",redirect(),name)[0] in (302,303,307)
              assert https("git.example.test",redirect(),name)[0] in (302,303,307)
          with subtest("Authelia signs in an LDAP user and Forgejo maps the group"):
              assert json.loads(api("repos/builder/tools"))["name"] == "tools"
              api("orgs", "-H 'Content-Type: application/json' -d '" + json.dumps({"username":"metrics-team", "visibility":"public"}) + "'")
              assert https("git.example.test","/metrics-team")[0] == 200
              assert https("git.example.test","/metrics")[0] == 404
              assert https("git.example.test","/api/healthz")[0] == 404
              sign_in("bob")
              assert json.loads(api("users/bob"))["is_admin"]
              teams = {t["name"]: t["id"] for t in json.loads(api("orgs/acme/teams"))}
              team = teams["writers"]
              release = teams["release"]
              maintainers = f"teams/{teams['maintainers']}"
              assert json.loads(api(maintainers))["permission"] == "admin"
              assert json.loads(api(maintainers + "/members/builder"))["login"] == "builder"
              assert {r["name"] for r in json.loads(api(maintainers + "/repos"))} == {"site", "extra"}
              assert json.loads(api(f"teams/{release}/members/builder"))["login"] == "builder"
              assert json.loads(api(f"teams/{release}/members/bob"))["login"] == "bob"
              assert [r["name"] for r in json.loads(api(f"teams/{release}/repos"))] == ["extra"]
              assert json.loads(api(f"teams/{team}/members/bob"))["login"] == "bob"
              assert https("git.example.test","/api/v1/user",options="-u bob:bob-ldap-password")[0] == 401
          with subtest("the directory email survives until the first deployment after sign-in"):
              for address in ["bob@home.test", "bob@example.test"]:
                  updated = api("admin/users/bob", "-X PATCH -H 'Content-Type: application/json' -d '" + json.dumps({"email":address}) + "'")
                  assert json.loads(updated)["email"] == address
              # The administrator can still see the ID of the secondary address.
              listing = https("git.example.test", "/admin/emails?q=bob@home.test", "bob")[2]
              [secondary] = re.findall(r'data-id="(\d+)" data-data-uid=', listing)
              account = "/user/settings/account"
              page = https("git.example.test", account, "bob")[2]
              assert "bob@home.test" in page and 'value="PRIMARY"' not in page
              assert https("git.example.test", account + "/email", "bob", "-d _method=PRIMARY -d id=" + secondary)[0] == 403
              assert json.loads(api("users/bob"))["email"] == "bob@example.test"
              page = https("git.example.test", "/user/settings/applications/tokens/new", "bob",
                           "-L -d name=offboarding -d resource=all -d scope=write:user")[2]
              [token] = re.findall(r"<p>([0-9a-f]{40})</p>", page)
              bob_auth = f"-H 'Authorization: token {token}'"
              assert json.loads(https("git.example.test", "/api/v1/user", options=bob_auth)[2])["login"] == "bob"
              for method, address in [("POST","other@example.test"), ("DELETE","bob@home.test")]:
                  assert https("git.example.test", "/api/v1/user/emails", options=bob_auth + " -X " + method, data={"emails":[address]})[0] == 403
              local = api("user/emails?sudo=builder", "-H 'Content-Type: application/json' -d '" + json.dumps({"emails":["other@example.test"]}) + "'")
              assert {e["email"] for e in json.loads(local)} == {"builder@example.test", "other@example.test"}
          with subtest("HTTPS write and SSH read through the gateway"):
              beta.succeed("ssh-keygen -q -t ed25519 -N \"\" -f /tmp/key")
              key = beta.succeed("cat /tmp/key.pub").strip()
              api("admin/users/idr-admin/keys", "-H 'Content-Type: application/json' -d '" + json.dumps({"key":key,"title":"check"}) + "'")
              hook = {"type":"forgejo","active":True,"events":["push"],"config":{"url":"http://origin.example.test/push","content_type":"json"}}
              api("repos/acme/site/hooks", "-H 'Content-Type: application/json' -d '" + json.dumps(hook) + "'")
              beta.succeed("git init -b main /tmp/site; cd /tmp/site; git -c user.name=Test -c user.email=test@example.test commit --allow-empty -m first; AUTH=\"" + auth + "\" git --config-env=http.extraHeader=AUTH push https://git.example.test/acme/site.git main")
              beta.wait_until_succeeds("grep 'POST /push HTTP' /var/log/nginx/hooks.log",timeout=30)
              migration = {"clone_addr":"http://${origin}/x/y","repo_owner":"metrics-team","repo_name":"y","service":"gitea"}
              api("repos/migrate", "--no-fail -H 'Content-Type: application/json' -d '" + json.dumps(migration) + "'")
              beta.succeed("grep '^192.168.1.1 .*GET /api/v1/version HTTP' /var/log/nginx/hooks.log")
              read = "GIT_SSH_COMMAND='ssh -i /tmp/key -o StrictHostKeyChecking=accept-new' git ls-remote ssh://git@git.example.test:2223/acme/site.git refs/heads/main"
              before = beta.succeed(read)
              assert "refs/heads/main" in before
          protections = "repos/acme/site/branch_protections"
          def rules():
              return {r["rule_name"]: r for r in json.loads(api(protections))}
          def patch_rule(name, **fields):
              api(protections + "/" + urllib.parse.quote(name, safe=""),
                  "-X PATCH -H 'Content-Type: application/json' -d '" + json.dumps(fields) + "'")
          push_release = f'AUTH="{auth}" git -C /tmp/site --config-env=http.extraHeader=AUTH push https://git.example.test/acme/site.git HEAD:refs/heads/release/v1 2>&1'
          with subtest("a branch pattern blocks direct pushes before the first release"):
              initial = rules()
              assert initial["nightly"]["push_whitelist_teams"] == ["Owners"]
              assert initial["nightly"]["push_whitelist_usernames"] == ["idr-admin"]
              assert initial["nightly"]["status_check_contexts"] == ["ci"]
              assert "staging" in initial
              rule = initial["release/*"]
              assert rule["apply_to_admins"] and rule["required_approvals"] == 1
              assert rule["enable_status_check"] and rule["status_check_contexts"] == ["ci"]
              assert "Not allowed to push to protected branch release/v1" in beta.fail(push_release)
              api(protections, "-H 'Content-Type: application/json' -d '" + json.dumps({"rule_name":"manual"}) + "'")
          with subtest("matching login and email do not authorize account adoption"):
              account = {"username":"temporary", "email":"temporary@example.test", "password":"Fixture-only-932!"}
              original = json.loads(api("admin/users", "-H 'Content-Type: application/json' -d '" + json.dumps(account) + "'"))
              api("admin/users/builder", "-X PATCH -H 'Content-Type: application/json' -d '" + json.dumps({"prohibit_login":True}) + "'")
              beta.succeed("/run/booted-system/specialisation/partial/bin/switch-to-configuration test")
              beta.wait_until_succeeds("journalctl -u forge | grep -q 'unmanaged local account temporary'",timeout=60)
              assert "build" not in [t["name"] for t in json.loads(api("orgs/acme/teams"))]
              api("admin/users/temporary", "-X DELETE")
          with subtest("a later failure leaves earlier grants tracked for rollback"):
              beta.wait_until_succeeds("journalctl -u forge | grep -q 'unknown repository'",timeout=60)
              assert json.loads(api("users/temporary"))["id"] != original["id"]
              assert json.loads(api("users/builder"))["prohibit_login"]
              build = next(t["id"] for t in json.loads(api("orgs/acme/teams")) if t["name"] == "build")
              assert json.loads(api(f"teams/{build}/members/temporary"))["login"] == "temporary"
              assert [r["name"] for r in json.loads(api(f"teams/{build}/repos"))] == ["site"]
              assert beta.wait_until_succeeds(read,timeout=45) == before
          with subtest("deployment withdraws access and preserves Git and SSH identity"):
              api(f"teams/{team}/repos/acme/extra","-X PUT")
              api(f"teams/{team}/members/idr-admin","-X PUT")
              api("admin/users/retiring/rename", "-H 'Content-Type: application/json' -d '" + json.dumps({"new_username":"renamed"}) + "'")
              beta.succeed("rm /run/allow-declarations", "cp /run/forgejo-forge/loaded.json /root/old", "/run/booted-system/specialisation/removed/bin/switch-to-configuration test")
              beta.wait_until_succeeds("grep -q '^idr_forgejo_apply_failing 1' /run/forgejo-forge/apply.prom",timeout=60)
              beta.fail("cmp /root/old /run/forgejo-forge/loaded.json")
              beta.wait_until_succeeds(read,timeout=45)
              assert not json.loads(api("users/bob"))["prohibit_login"]
              assert len(json.loads(api(f"teams/{team}/repos"))) == 2
              assert not rules()["release/*"]["enable_push"]
              publish()

              with subtest("disabling the whitelist cannot silently disable deploy keys"):
                  beta.wait_until_succeeds("journalctl -u forge | grep -q 'would clear push_whitelist_deploy_keys'", timeout=60)
                  unchanged = rules()
                  assert unchanged["nightly"]["enable_push_whitelist"] and unchanged["nightly"]["push_whitelist_deploy_keys"]
                  assert "staging" in unchanged
                  patch_rule("nightly", enable_push=True, enable_push_whitelist=False, push_whitelist_deploy_keys=False)

              beta.wait_until_succeeds(applied,timeout=60)
              assert json.loads(api("users/bob"))["prohibit_login"]
              wait_for_forge()
              assert https("git.example.test", "/api/v1/user", options=bob_auth)[0] == 403
              assert json.loads(api("users/renamed"))["prohibit_login"]
              assert json.loads(api("users/temporary"))["prohibit_login"]
              assert json.loads(api(f"teams/{build}/members")) == []
              assert json.loads(api(f"teams/{build}/repos")) == []
              assert json.loads(api(f"teams/{team}/members")) == []
              assert [r["name"] for r in json.loads(api(f"teams/{team}/repos"))] == ["site"]
              assert json.loads(api(f"teams/{team}"))["units_map"] == {"repo.code": "read"}
              assert json.loads(api(f"teams/{release}/members")) == []
              assert json.loads(api(f"teams/{release}/repos")) == []
              restricted = json.loads(api(maintainers))
              assert not restricted["includes_all_repositories"]
              assert restricted["permission"] == "write" and restricted["units_map"] == {"repo.code": "write"}
              assert json.loads(api(maintainers + "/members")) == []
              assert [r["name"] for r in json.loads(api(maintainers + "/repos"))] == ["site"]
              # Whoever leaves is gone before the team's access changes.
              assert re.search(f"DELETE /api/v1/{maintainers}/members/builder .*PATCH /api/v1/{maintainers} ", beta.succeed("journalctl -u forge -o cat"), re.DOTALL)
              assert json.loads(api("users/builder"))["prohibit_login"]
              assert json.loads(api("repos/acme/extra"))["name"] == "extra"
              assert beta.wait_until_succeeds(read,timeout=60) == before
          with subtest("deployment updates one rule, withdraws another and preserves an operator's rule"):
              updated = rules()
              assert "staging" not in updated and "manual" in updated
              assert updated["nightly"]["status_check_contexts"] == ["CI"]
              assert updated["release/*"]["required_approvals"] == 2
              beta.succeed(push_release)
          with subtest("removing admin-group stops promoting new members of the same group"):
              sign_in("carol")
              assert json.loads(api(f"teams/{team}/members/carol"))["login"] == "carol"
              assert not json.loads(api("users/carol"))["is_admin"]
          with subtest("only suspensions imposed by the module are lifted on return"):
              api("admin/users/renamed/rename", "-H 'Content-Type: application/json' -d '" + json.dumps({"new_username":"retiring"}) + "'")
              beta.succeed("/run/booted-system/bin/switch-to-configuration test")
              with subtest("disabling pushes cannot silently discard the whitelist on rollback"):
                  beta.wait_until_succeeds("journalctl -u forge | grep -q 'would clear enable_push_whitelist'", timeout=60)
                  rule = rules()["release/*"]
                  assert rule["enable_push"] and rule["enable_push_whitelist"] and rule["required_approvals"] == 2
                  patch_rule("release/*", enable_push=False, enable_push_whitelist=False)
              beta.wait_until_succeeds(applied,timeout=60)
              for name in ["retiring", "bob"]:
                  returned = json.loads(api("users/" + name))
                  assert returned["active"] and not returned["prohibit_login"], name
              assert json.loads(api(maintainers))["includes_all_repositories"]
              assert {r["name"] for r in json.loads(api(maintainers + "/repos"))} == {"site", "extra"}
              assert json.loads(api("users/builder"))["prohibit_login"]
              restored = rules()
              assert "staging" in restored and "manual" in restored
              assert not restored["release/*"]["enable_push"]
        '';
    });
  };
}
