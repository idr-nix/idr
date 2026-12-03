# Authelia as the OpenID Connect provider: discovery, keys, the code flow with
# PKCE, its refusals and authorization policies, and agentgateway's UI, whose
# login goes to Authelia through the ingress, which the gateway reaches by the
# portal's public name.
top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.authelia-oidc = pkgs.testers.runNixOSTest ({
      autheliaFixture,
      meshFixture,
      ...
    }: let
      inherit (autheliaFixture) fixtures file psk ingressId autheliaId;
      gatewayId = "666666666666";
    in {
      imports = [(lib.modules.importApply ./fixture.nix {inherit top;})];
      name = "authelia-oidc";

      nodes = {
        alpha = {nodes, ...}: {
          system.services.ingress = autheliaFixture.ingressWithGlobalAuthz [
            nodes.beta.system.services.auth.idr.envoy.gateways.public.module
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
        beta = {
          # The deployment's CA, which the gateway's workload trusts with the system.
          security.pki.certificateFiles = ["${fixtures}/ca.pem"];
          system.services.auth = {config, ...}: {
            imports = [top.self.modules.service.authelia autheliaFixture.examples.oidc];
            idr.mesh.id = autheliaId;
            idr.envoy.gateways.public = {
              id = ingressId;
              inherit psk;
              ingress = {};
            };
            # A client for the test's own requests, beside agentgateway's.
            idr.secrets-source.tester-client-digest = file "tester-client-digest";
            idr.authelia.settings.identity_providers.oidc.clients = [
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
            idr.secrets-source = {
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
