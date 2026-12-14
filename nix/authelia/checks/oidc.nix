# Authelia as the OpenID Connect provider: discovery, keys, the code flow with
# PKCE, its refusals and authorization policies, and agentgateway's UI, whose
# login goes to Authelia through the ingress, which the gateway reaches by the
# portal's public name. A machine gets tokens from it: its own as a client,
# and a user's, who confirms the machine once.
top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.authelia-oidc = pkgs.testers.runNixOSTest ({
      autheliaFixture,
      meshFixture,
      nodes,
      ...
    }: let
      inherit (autheliaFixture) fixtures file psk ingressId autheliaId hosts;
      gatewayId = "666666666666";
    in {
      imports = [(lib.modules.importApply ./fixture.nix {inherit top;})];
      name = "authelia-oidc";

      nodes = {
        alpha = {nodes, ...}: {
          system.services.ingress = autheliaFixture.ingressWithGlobalAuthz [
            nodes.beta.system.services.auth.idr.envoy.gateways.public.module
            nodes.beta.system.services.inbox.idr.envoy.gateways.public.module
            {
              idr.envoy.resources.listeners = [
                {
                  name = "https";
                  listener_filters = [
                    {
                      name = "envoy.filters.listener.tls_inspector";
                      typed_config."@type" = "type.googleapis.com/envoy.extensions.filters.listener.tls_inspector.v3.TlsInspector";
                    }
                  ];
                  filter_chain_matcher.matcher_tree = {
                    input = {
                      name = "server-name";
                      typed_config."@type" = "type.googleapis.com/envoy.extensions.matching.common_inputs.network.v3.ServerNameInput";
                    };
                    custom_match = {
                      name = "domains";
                      typed_config = {
                        "@type" = "type.googleapis.com/xds.type.matcher.v3.ServerNameMatcher";
                        domain_matchers = [
                          {
                            domains = ["*.example.test"];
                            on_match.action = {
                              name = "wildcard";
                              typed_config = {
                                "@type" = "type.googleapis.com/google.protobuf.StringValue";
                                value = "wildcard";
                              };
                            };
                          }
                        ];
                      };
                    };
                  };
                }
              ];
            }
            nodes.beta.system.services.gateway.idr.envoy.gateways.public.module
            # The gateway reaches the portal through the ingress.
            {
              idr.mesh.peers.${gatewayId}.inbound = [
                {
                  proto = "tcp";
                  port = 443;
                }
              ];
            }
          ];
        };
        beta = {config, ...}: {
          imports = [top.self.modules.nixos.oidc-tokens top.self.modules.nixos.systemd];
          # The deployment's CA, which the gateway's workload trusts with the system.
          security.pki.certificateFiles = ["${fixtures}/ca.pem"];
          # The machine's own token, with a follower of each kind. Its service
          # asks the portal by its public name, which only it has from a hosts
          # file here: the gateway's workload has the name from the mesh.
          idr.oidc-tokens.machine = {
            issuer = "https://auth.example.test";
            clientId = "machine";
            clientSecret = file "tester-client-secret";
            files = {
              token.template = "$ACCESS_TOKEN";
              header.template = "Authorization: Bearer $ACCESS_TOKEN";
              expiry.exec = pkgs.writers.writeNu "expiry" ''
                $"($env.CLIENT_ID) ($env.ISSUER) ($env.EXPIRES_AT)"
              '';
            };
          };
          # A user's token, for which the machine asks them once.
          idr.oidc-tokens.user = {
            issuer = "https://auth.example.test";
            clientId = "workstation";
            grant = "device_code";
            parameters.scope = "openid offline_access profile";
            claims.preferred_username = "alice";
            files.identity.template = "$ID_TOKEN";
          };
          idr.secrets-restarts = [
            {
              service = "restarts-for-token";
              target = config.idr.oidc-tokens.machine.files.token.restartTarget;
            }
          ];
          # A follower of a secret that the machine generates from the token.
          # The secret waits for the token at boot, and so does the test with
          # starting the follower.
          idr.systemd.services.restarts-for-environment.environment.TOKEN = config.idr.oidc-tokens.machine.files.token;
          systemd.services = let
            inherit (config.idr.oidc-tokens.machine.files) token header;
            sleep = "${pkgs.coreutils}/bin/sleep infinity";
            portal = {
              BindReadOnlyPaths = ["${pkgs.writeText "hosts" "${hosts.alpha} auth.example.test\n"}:/etc/hosts"];
              InaccessiblePaths = ["/run/nscd"];
            };
          in {
            idr-oidc-token-machine.serviceConfig = portal;
            idr-oidc-token-user.serviceConfig = portal;
            restarts-for-token = {
              wantedBy = ["multi-user.target"];
              wants = [token.restartTarget];
              after = [token.restartTarget];
              serviceConfig.ExecStart = sleep;
            };
            restarts-for-environment.serviceConfig.ExecStart = sleep;
            reloads-for-header = {
              wantedBy = ["multi-user.target"];
              wants = [header.reloadTarget];
              after = [header.reloadTarget];
              unitConfig.ReloadPropagatedFrom = [header.reloadTarget];
              serviceConfig = {
                ExecStart = sleep;
                ExecReload = "${pkgs.coreutils}/bin/touch /run/header-reloaded";
              };
            };
          };
          system.services.inbox = {
            imports = [top.self.modules.service.mailpit];
            idr.mesh.id = "dddddddddddd";
            idr.envoy.gateways.public = {
              id = ingressId;
              inherit psk;
              ingress.tlsListeners = ["https"];
            };
            idr.mailpit.oidc = {
              host = "mail.example.test";
              issuer = "https://auth.example.test";
              caBundle = "${fixtures}/ca.pem";
              clientId = "mailpit";
              clientSecret = file "tester-client-secret";
              cookieSecret = file "agentgateway-cookie";
              readGroups = ["staff"];
              writeGroups = ["admins"];
            };
          };
          system.services.auth = {config, ...}: {
            imports = [top.self.modules.service.authelia autheliaFixture.examples.oidc];
            idr.mesh.id = autheliaId;
            idr.envoy.gateways.public = {
              id = ingressId;
              inherit psk;
              ingress = {};
            };
            # A client for the test's own requests, beside agentgateway's.
            idr.secrets.tester-client-digest = file "tester-client-digest";
            # The machine that a user confirms may be off for this long.
            idr.authelia.settings.identity_providers.oidc.lifespans.custom.workstation.refresh_token = "30 days";
            # Its ID tokens name the user.
            idr.authelia.settings.identity_providers.oidc.claims_policies.workstation.id_token = ["preferred_username"];
            idr.authelia.settings.identity_providers.oidc.claims_policies.mailpit.id_token = ["groups"];
            idr.authelia.settings.identity_providers.oidc.clients = [
              {
                client_id = "mailpit";
                client_secret = config.idr.secrets.tester-client-digest;
                authorization_policy = "one_factor";
                claims_policy = "mailpit";
                redirect_uris = ["https://mail.example.test/oauth/callback"];
                scopes = ["openid" "groups"];
                require_pkce = true;
                pkce_challenge_method = "S256";
                consent_mode = "implicit";
                token_endpoint_auth_method = "client_secret_basic";
              }
              {
                client_id = "tester";
                client_secret = config.idr.secrets.tester-client-digest;
                authorization_policy = "one_factor";
                redirect_uris = ["https://client.example.test/callback"];
                scopes = ["openid" "profile" "groups"];
                require_pkce = true;
                pkce_challenge_method = "S256";
                consent_mode = "implicit";
                token_endpoint_auth_method = "client_secret_basic";
              }
              # The machine itself, whose tokens are signed and name an audience.
              {
                client_id = "machine";
                client_secret = config.idr.secrets.tester-client-digest;
                grant_types = ["client_credentials"];
                audience = ["farm"];
                requested_audience_mode = "implicit";
                access_token_signed_response_alg = "RS256";
                token_endpoint_auth_method = "client_secret_basic";
              }
              # A machine that a user confirms, and that renews their tokens.
              {
                client_id = "workstation";
                public = true;
                authorization_policy = "one_factor";
                lifespan = "workstation";
                claims_policy = "workstation";
                grant_types = ["urn:ietf:params:oauth:grant-type:device_code" "refresh_token"];
                scopes = ["openid" "offline_access" "profile"];
                token_endpoint_auth_method = "none";
              }
            ];
          };
          # agentgateway's UI behind its OIDC policy, as in the README.
          system.services.gateway = {config, ...}: let
            name = "${config.idr.mesh.id}-ui";
          in {
            imports = [top.self.modules.service.agentgateway-server top.self.modules.service.envoy-gateways];
            idr.mesh = {
              id = gatewayId;
              peers.${ingressId} = {
                # The issuer's name leads to the ingress.
                names = ["auth.example.test"];
                inbound = [
                  {
                    proto = "tcp";
                    port = 8081;
                  }
                ];
              };
            };
            idr.secrets = {
              oidc-cookie = file "agentgateway-cookie";
              oidc-client = file "agentgateway-client-secret";
            };
            idr.agentgateway-server = {
              oidcCookieSecret = config.idr.secrets.oidc-cookie;
              gateways.ui.port = 8081;
              ui = {
                gateways = ["ui"];
                policies.oidc = {
                  issuer = "https://auth.example.test";
                  clientId = "agentgateway";
                  clientSecret = config.idr.secrets.oidc-client;
                  redirectURI = "https://gateway.example.test/oauth/callback";
                  scopes = ["profile" "email" "groups"];
                };
              };
            };
            idr.envoy.gateways.public = {
              id = ingressId;
              inherit psk;
              ingress.envoy.resources = {
                routes = [
                  {
                    name = config.idr.envoy.gateways.public.ingress.routes;
                    virtual_hosts = [
                      {
                        inherit name;
                        domains = ["gateway.example.test"];
                        # The gateway's own OIDC policy serves this host.
                        typed_per_filter_config."envoy.filters.http.ext_authz" = {
                          "@type" = "type.googleapis.com/envoy.extensions.filters.http.ext_authz.v3.ExtAuthzPerRoute";
                          disabled = true;
                        };
                        routes = [
                          {
                            match.prefix = "/";
                            route.cluster = name;
                          }
                        ];
                      }
                    ];
                  }
                ];
                clusters = [
                  {
                    inherit name;
                    type = "STRICT_DNS";
                    dns_lookup_family = "V6_ONLY";
                    load_assignment = {
                      cluster_name = name;
                      endpoints = [
                        {
                          lb_endpoints = [
                            {
                              endpoint.address.socket_address = {
                                address = "${config.idr.mesh.id}.mesh";
                                port_value = 8081;
                              };
                            }
                          ];
                        }
                      ];
                    };
                  }
                ];
              };
            };
            systemd.service.wantedBy = lib.mkOverride 900 [];
          };
        };
      };

      testScript =
        meshFixture.script
        + autheliaFixture.script
        + ''
          import base64, hashlib, os, re, urllib.parse

          def ready():
              beta.wait_for_unit("auth.service")
              wait_registered(beta, "auth")
              portal_ready(protected=False)

          def location(_headers):
              # As sent: codes and states are case-sensitive.
              found = re.search(r"^location: (\S+)", raw_headers, re.MULTILINE | re.IGNORECASE)
              return found.group(1) if found else ""

          def query(url):
              return urllib.parse.parse_qs(urllib.parse.urlsplit(url).query)

          def claims(token):
              payload = token.split(".")[1]
              return json.loads(base64.urlsafe_b64decode(payload + "=" * (-len(payload) % 4)))

          def authorize(jar, client="tester", redirect="https://client.example.test/callback", pkce=True):
              verifier = base64.urlsafe_b64encode(os.urandom(32)).rstrip(b"=").decode()
              parameters = {
                  "client_id": client,
                  "response_type": "code",
                  "redirect_uri": redirect,
                  "scope": "openid profile groups",
                  "state": "state-" + os.urandom(8).hex(),
                  "nonce": "nonce-" + os.urandom(8).hex(),
              }
              if pkce:
                  parameters["code_challenge"] = base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).rstrip(b"=").decode()
                  parameters["code_challenge_method"] = "S256"
              status, headers, body = https("auth.example.test", "/api/oidc/authorization?" + urllib.parse.urlencode(parameters), jar)
              return status, location(headers), verifier, body

          start_all()
          alpha.wait_for_unit("idr-etcd-rbac-main.service")
          alpha.succeed("systemctl start ingress.service")
          alpha.wait_for_unit("ingress.service")
          wait_registered(alpha, "ingress")
          ready()

          with subtest("only verified ID token groups authorize the inbox and its live updates"):
              wait_registered(beta, "inbox")
              alpha.wait_until_succeeds("curl -s --unix-socket /run/idr-envoy-ingress/admin http://admin/clusters "
                                        "| grep 'dddddddddddd-mailpit::.*health_flags::healthy'", timeout=90)
              host = "mail.example.test"
              messages = "/api/v1/messages"
              assert https(host, options="--header 'Host: auth.example.test'")[0] == 421
              assert https("auth.example.test", options=f"--header 'Host: {host}'")[0] == 421
              beta.succeed("printf 'Subject: permissions\r\n\r\nHello\r\n' | " +
                           inside("curl -fsS smtp://[::1]:1025 --mail-from alice@example.test --mail-rcpt bob@example.test -T -", "inbox"))
              forged = "--header 'Remote-Groups: admins' --header 'Authorization: Bearer forged'"
              assert https(host, messages, options=forged)[0] == 302
              for user in ["carol", "bob", "alice"]:
                  jar = "mail-" + user
                  assert login(jar, user, user + "-password")[0] == 200
                  status, headers, _ = https(host, messages, jar)
                  url = location(headers)
                  assert status == 302 and query(url)["code_challenge_method"] == ["S256"], url
                  for target in ["auth.example.test", host]:
                      assert url.startswith("https://" + target + "/"), url
                      path = urllib.parse.urlsplit(url)._replace(scheme="", netloc="").geturl()
                      status, headers, body = https(target, path, jar)
                      assert status in (302, 303), (status, headers, body)
                      url = location(headers)
                  status, _, body = https(host, messages, jar, options=forged)
                  assert status == (403 if user == "carol" else 200), (user, status, body)
                  if user == "bob":
                      message = json.loads(body)["messages"][0]
                      assert message["Subject"] == "permissions" and not message["Read"], message
                      selected = "/api/v1/message/" + message["ID"]
                      assert https(host, selected, jar)[0] == 200
                      assert "Hello" in https(host, selected + "/raw", jar)[2]
                  for method, path, data in [("PUT", messages, {"Read": False}), ("DELETE", messages, {})]:
                      status, _, body = https(host, path, jar, options=forged + " --request " + method, data=data)
                      assert status == (200 if user == "alice" else 403), (user, status, body)
                      if method == "PUT" and user != "carol":
                          tag = {"IDs": [message["ID"]], "Tags": ["checked"]}
                          status, _, _ = https(host, "/api/v1/tags", jar, options="--request PUT", data=tag)
                          assert status == (200 if user == "alice" else 403), status
                          saved = json.loads(https(host, messages, jar)[2])["messages"][0]
                          assert saved["Read"] == (user == "bob"), saved
                          assert ("checked" in saved["Tags"]) == (user == "alice"), saved
                  for path in ["/api/v1/send", "/api/v1/message/id/release"]:
                      assert https(host, path, jar, data={})[0] == 403
              assert json.loads(https(host, messages, "mail-bob")[2])["total"] == 0
              beta.succeed("""awk '$6 == "IdToken" && $7 !~ /[.]/ {found=1} END {exit !found}' /tmp/mail-bob""")
              _, stream = beta.execute("timeout 3 curl -siN --http1.1 --cacert ${fixtures}/ca.pem --cookie /tmp/mail-bob "
                           "--resolve mail.example.test:443:[${hosts.alpha}] -H 'Connection: Upgrade' -H 'Upgrade: websocket' "
                           "-H 'Sec-WebSocket-Version: 13' -H 'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==' "
                           "https://mail.example.test/api/events")
              assert "101 Switching Protocols" in stream and '"Type":"stats"' in stream, stream

          with subtest("discovery names the portal's public URL, and the keys are Authelia's"):
              status, _, body = https("auth.example.test", "/.well-known/openid-configuration")
              assert status == 200, status
              discovery = json.loads(body)
              assert discovery["issuer"] == "https://auth.example.test", discovery
              assert discovery["token_endpoint"].startswith("https://auth.example.test/"), discovery
              assert ".mesh" not in body, body
              keys = json.loads(https("auth.example.test", urllib.parse.urlsplit(discovery["jwks_uri"]).path)[2])["keys"]
              assert [key["kid"] for key in keys] == ["main"], keys
              assert "d" not in keys[0], keys

          with subtest("the code flow with PKCE gives a signed ID token for the client"):
              assert login("alice", "alice", "alice-password")[0] == 200
              status, url, verifier, body = authorize("alice")
              assert status in (302, 303) and url.startswith("https://client.example.test/callback?"), (status, url, body)
              code = query(url)["code"][0]
              form = " ".join(f"--data-urlencode '{field}'" for field in [
                  "grant_type=authorization_code", f"code={code}", "redirect_uri=https://client.example.test/callback", f"code_verifier={verifier}"])
              status, _, body = https("auth.example.test", "/api/oidc/token", options=f"--user tester:$(cat ${fixtures}/tester-client-secret) {form}")
              assert status == 200, (status, body)
              token = json.loads(body)
              part = token["id_token"].split(".")[0]
              header = json.loads(base64.urlsafe_b64decode(part + "=" * (-len(part) % 4)))
              assert header["kid"] == "main", header
              identity = claims(token["id_token"])
              assert identity["iss"] == "https://auth.example.test" and "tester" in identity["aud"], identity
              # The code works once, and only with its verifier.
              status, _, _ = https("auth.example.test", "/api/oidc/token", options=f"--user tester:$(cat ${fixtures}/tester-client-secret) {form}")
              assert status == 400, status

          with subtest("the provider refuses unknown redirects and requests without PKCE"):
              status, url, _, _ = authorize("alice", redirect="https://evil.example.test/callback")
              assert not url.startswith("https://evil.example.test"), url
              status, url, _, _ = authorize("alice", pkce=False)
              assert "code" not in query(url) and query(url).get("error") == ["invalid_request"], url
              status, _, _ = https("auth.example.test", "/api/oidc/token", options="--user tester:wrong --data-urlencode grant_type=authorization_code --data-urlencode code=x")
              assert status == 401, status

          with subtest("each client's authorization policy decides, apart from the access control rules"):
              assert login("bob", "bob", "bob-password")[0] == 200
              # The tester's policy admits any user with one factor.
              status, url, _, _ = authorize("bob")
              assert "code" in query(url), url
              # agentgateway's admits only admins.
              status, url, _, _ = authorize("bob", client="agentgateway", redirect="https://gateway.example.test/oauth/callback")
              assert "code" not in query(url) and query(url).get("error") == ["access_denied"], url

          beta.succeed("systemctl start gateway.service")
          beta.wait_for_unit("gateway.service")
          wait_registered(beta, "gateway")
          # Once the ingress has resolved the gateway anew.
          beta.wait_until_succeeds(
              "status=$(curl --noproxy '*' --silent --max-time 10 --cacert ${fixtures}/ca.pem --output /dev/null --write-out '%{http_code}'"
              + " --resolve gateway.example.test:443:[${autheliaFixture.hosts.alpha}] https://gateway.example.test/ui/); test $status != 503 -a $status != 000",
              timeout=60,
          )

          with subtest("agentgateway's UI sends browsers to Authelia, and lets admins in"):
              # The UI sends browsers to its login page, whose link starts the flow.
              status, headers, _ = https("gateway.example.test", "/ui/", "alice", options="--header 'Accept: text/html'")
              assert status in (302, 303, 307) and location(headers).startswith("/ui/login?"), (status, headers)
              status, headers, _ = https("gateway.example.test", "/api/auth/login?returnTo=%2Fui%2F", "alice", options="--header 'Accept: text/html'")
              url = location(headers)
              assert url.startswith("https://auth.example.test/api/oidc/authorization?"), url
              assert query(url)["code_challenge_method"] == ["S256"], url
              # Alice already has a session at the portal.
              status, headers, body = https("auth.example.test", urllib.parse.urlsplit(url)._replace(scheme="", netloc="").geturl(), "alice")
              callback = location(headers)
              assert callback.startswith("https://gateway.example.test/oauth/callback?code="), (status, callback, body)
              # agentgateway exchanges the code over its own connection to the portal.
              status, headers, _ = https("gateway.example.test", urllib.parse.urlsplit(callback)._replace(scheme="", netloc="").geturl(), "alice")
              assert status in (302, 303, 307), (status, headers)
              status, _, body = https("gateway.example.test", "/ui/", "alice", options="--header 'Accept: text/html'")
              assert status == 200, (status, body)

          with subtest("agentgateway does not let in a user that its client's policy refuses"):
              https("gateway.example.test", "/api/auth/login?returnTo=%2Fui%2F", "bob", options="--header 'Accept: text/html'")
              url = location("")
              status, headers, _ = https("auth.example.test", urllib.parse.urlsplit(url)._replace(scheme="", netloc="").geturl(), "bob")
              callback = location(headers)
              assert "error=access_denied" in callback, callback
              # The callback gives bob no session.
              https("gateway.example.test", urllib.parse.urlsplit(callback)._replace(scheme="", netloc="").geturl(), "bob")
              assert https("gateway.example.test", "/ui/", "bob", options="--header 'Accept: text/html'")[0] in (302, 303, 307)

          with subtest("a machine keeps a token of its own in its files, and tells their followers of the next"):
              directory = "/run/idr-oidc-token-machine"
              beta.wait_until_succeeds(f"test -s {directory}/token", timeout=60)
              token = beta.succeed(f"cat {directory}/token")
              assert claims(token)["client_id"] == "machine" and claims(token)["aud"] == ["farm"], claims(token)
              assert beta.succeed(f"cat {directory}/header") == f"Authorization: Bearer {token}"
              client, issuer, expires = beta.succeed(f"cat {directory}/expiry").split()
              assert (client, issuer) == ("machine", "https://auth.example.test") and int(expires) > int(beta.succeed("date +%s"))
              # The files' group reads them, and no other user.
              read = "systemd-run --quiet --wait --pipe --property=DynamicUser=yes {} cat " + directory + "/token"
              assert beta.succeed(read.format("--property=SupplementaryGroups=${nodes.beta.idr.oidc-tokens.machine.group}")) == token
              beta.fail(read.format(""))
              beta.fail("systemd-run --quiet --wait --pipe --property=DynamicUser=yes --property=SupplementaryGroups=${nodes.beta.idr.oidc-tokens.machine.group} --property=ReadWritePaths=" + directory + " touch " + directory + "/planted")
              beta.wait_until_fails("systemctl is-active --quiet idr-oidc-renewed-machine.service")
              invocation = "systemctl show --property=InvocationID --value {}.service"
              given = "tr '\\0' '\\n' < /proc/$(systemctl show --property=MainPID --value restarts-for-environment.service)/environ | sed -n 's/^TOKEN=//p'"
              beta.wait_until_succeeds("test -s ${nodes.beta.idr.secrets.restarts-for-environment-env.path}", timeout=30)
              beta.succeed("systemctl start restarts-for-environment.service")
              assert beta.succeed(given).strip() == token
              restarted = {unit: beta.succeed(invocation.format(unit)).strip() for unit in ["restarts-for-token", "restarts-for-environment"]}
              beta.succeed("rm -f /run/header-reloaded", "systemctl restart idr-oidc-token-machine.service")
              beta.wait_until_succeeds(f"test \"$(cat {directory}/token)\" != {token}", timeout=30)
              beta.wait_until_succeeds("test -e /run/header-reloaded", timeout=30)
              for unit, before in restarted.items():
                  beta.wait_until_succeeds(f"test \"$({invocation.format(unit)})\" != {before}", timeout=30)
              assert beta.succeed(given).strip() == beta.succeed(f"cat {directory}/token")

          with subtest("a user confirms a machine once, which then renews their tokens itself"):
              # Any user of the machine reads what the service asks for.
              told = "runuser --user nobody -- systemctl show --property=StatusText --value idr-oidc-token-user.service"
              def confirm(jar):
                  beta.wait_until_succeeds(told + " | grep -q '^Confirm the code'", timeout=60)
                  asked = re.search(r"Confirm the code (\S+) at https://auth\.example\.test/\S+", beta.succeed(told))
                  assert asked is not None
                  code = asked.group(1)
                  # The portal's page at that address confirms the code so.
                  status, _, body = https("auth.example.test", "/api/oidc/consent", jar,
                                          data={"client_id": "workstation", "consent": True, "claims": [], "subflow": "device_authorization", "user_code": code})
                  assert status == 200, body
                  flow = json.loads(body)["data"]["flow_id"]
                  assert https("auth.example.test", "/api/oidc/device-authorization", jar, options=f"--request PUT --data flow_id={flow} --data user_code={code}")[0] == 200
                  return code

              # The machine expects alice, and asks again when bob confirms.
              refused = confirm("bob")
              beta.wait_until_succeeds(told + f" | grep '^Confirm the code' | grep -qv {refused}", timeout=60)
              confirm("alice")
              identity = "/run/idr-oidc-token-user/identity"
              beta.wait_until_succeeds(f"test -s {identity}", timeout=30)
              first = beta.succeed(f"cat {identity}")
              assert claims(first)["preferred_username"] == "alice", claims(first)
              # The next token needs no one: the service kept the refresh token.
              beta.succeed("systemctl restart idr-oidc-token-user.service")
              beta.wait_until_succeeds(f"test \"$(cat {identity})\" != {first}", timeout=30)
              assert claims(beta.succeed(f"cat {identity}"))["sub"] == claims(first)["sub"]
              assert "Confirm the code" not in beta.succeed(told)

          with subtest("an invalid runtime client credential fails validation without reaching the journal"):
              beta.succeed("systemctl stop auth.service")
              sentinel = "synthetic-oidc-validation-marker"
              beta.succeed(f"printf '%s%s\\n' '$invalid$' '{sentinel}' > /run/idr-secrets/svc-auth--tester-client-digest")
              beta.fail("systemctl start auth.service")
              beta.fail("systemctl is-active auth.service")
              beta.wait_until_succeeds("journalctl --unit=auth.service --no-pager | grep -Fq 'Authelia configuration validation failed.'", timeout=15)
              assert sentinel not in journal(beta, "auth.service")
        '';
    });
  };
}
