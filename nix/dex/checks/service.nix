# Two replicas of Dex behind the ingress. A second Dex is the external
# provider, with a password account and a directory of its own.
top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.dex = pkgs.testers.runNixOSTest ({
      autheliaFixture,
      meshFixture,
      nodes,
      postgresqlFixture,
      ...
    }: let
      inherit (postgresqlFixture) value psk;
      inherit (autheliaFixture) fixtures ingressId;
      id = "de0000000001";
      providerId = "de0000000002";
      auth = nodes.alpha.system.services.auth;
      provider = nodes.beta.system.services.provider;
      application = "https://grafana.example.test/callback";
      prepared = auth.idr.dex.clients.grafana.secrets.grafana-b;
      gateway = {
        id = ingressId;
        inherit psk;
        ingress.tlsListeners = ["https"];
      };
      # carol keeps the temporary password carol-password.
      hash = "$6$dexcheck$sS.AmqpoDrNzIwxYzgxRgpXT84xwQNlwKIds.7qMrZAQ7HgfeV5G7395S5EcSboaXGOABjiyAqTE/DU2py0/K.";
      person = name: {
        firstName = name;
        lastName = "Test";
        mail = "${name}@example.test";
      };
    in {
      name = "dex";
      imports = [
        (lib.modules.importApply ../../postgresql/checks/fixture.nix {inherit top;})
        (lib.modules.importApply ../../authelia/checks/fixture.nix {
          inherit top;
          withMesh = false;
        })
      ];

      defaults = {
        imports = [(lib.modules.importApply ../../telemetry/checks/collector.nix {inherit top;})];
        environment.systemPackages = [pkgs.step-cli];
        system.services.auth = {config, ...}: {
          imports = [
            top.self.modules.service.dex
            nodes.alpha.system.services.orders.idr.postgresql.clients.auth.module
            provider.idr.dex.clients.auth.module
          ];
          idr.mesh = {
            inherit id;
            rolling.enable = true;
            # The provider's name leads to the ingress.
            peers.${ingressId}.names = ["login.example.test"];
          };
          idr.envoy.gateways.public = gateway;
          idr.secrets.grafana = {
            sopsFile = lib.mkDefault ../../testing/fixtures/runtime-secrets/generated.enc.json;
            format = "json";
            key = "password";
            generate.password = {};
          };
          idr.dex = {
            ingress.gateways = ["public"];
            clients.grafana = {
              secret = config.idr.secrets.grafana;
              rotation.names = ["grafana" "grafana-b" "grafana-c"];
              settings.redirectURIs = [application];
            };
            settings = {
              issuer = "https://auth.example.test";
              oauth2.skipApprovalScreen = true;
              storage = let
                pg = config.idr.postgresql-client.auth;
              in {
                type = "postgres";
                config = {
                  inherit (pg) host port database user;
                  ssl.mode = "disable";
                };
              };
              connectors = let
                client = config.idr.dex-client.auth;
              in [
                {
                  type = "oidc";
                  id = "external";
                  name = "External";
                  config = {
                    inherit (client) issuer clientID clientSecret;
                    redirectURI = "https://auth.example.test/callback";
                    rootCAs = ["${fixtures}/ca.pem"];
                    scopes = ["profile" "email" "offline_access"];
                    # Its default makes the provider ask for consent.
                    promptType = "";
                  };
                }
              ];
            };
          };
        };
        specialisation.rotated.configuration.system.services.auth.idr.secrets.grafana.sopsFile = ../../testing/fixtures/runtime-secrets/promoted.enc.json;
      };

      nodes.alpha.system.services = {
        orders = {
          imports = [postgresqlFixture.orders];
          idr.postgresql.clients.auth = {
            meshId = id;
            inherit psk;
          };
        };
        ingress = autheliaFixture.ingress [
          auth.idr.envoy.gateways.public.module
          provider.idr.envoy.gateways.public.module
          autheliaFixture.wildcardSni
          {
            systemd.service.wantedBy = lib.mkOverride 800 ["multi-user.target"];
            idr.mesh.peers.${id}.inbound.https = {
              proto = "tcp";
              port = 443;
            };
          }
        ];
      };

      nodes.beta = {config, ...}: let
        # Unlike `nodes`, this follows the specialisation.
        inherit (config.system.services.auth.idr.dex) clients;
      in {
        idr.network.namespaces.grafana = {};
        virtualisation.fileSystems."/srv/staff" = {
          device = "tmpfs";
          fsType = "tmpfs";
        };
        users.groups.directory = {};
        users.users.directory = {
          isSystemUser = true;
          group = "directory";
        };
        system.services = {
          grafana = {config, ...}: {
            imports = [clients.grafana.module postgresqlFixture.client];
            idr.network.join = "grafana";
            systemd.service = {
              environment.CLIENT_ID = config.idr.dex-client.grafana.clientID;
              serviceConfig.LoadCredential = "secret:${config.idr.dex-client.grafana.clientSecret.path}";
            };
          };
          directory = {
            imports = [(lib.modules.importApply ../../ldap/service-module.nix (top // {idr-lib = top.idr-lib // {team = {};};}))];
            idr.network.join = "provider";
            idr.ldap = {
              domain = "example.test";
              passwordVolume = {
                user = "directory";
                mount = "/srv/staff";
              };
              clients.provider.passwords = [(value "synthetic-reader")];
              users = {
                bob = person "bob" // {passwordHashes = [(value hash)];};
                carol = person "carol" // {initialPasswordHash = hash;};
              };
            };
          };
          provider = {config, ...}: {
            imports = [
              top.self.modules.service.dex
              nodes.beta.system.services.directory.idr.ldap.clients.provider.module
            ];
            idr.mesh.id = providerId;
            idr.dataDirs.default.path = "/srv/provider";
            idr.envoy.gateways.public = gateway;
            # The hash of "password".
            idr.secrets.alice = value "$2a$10$2b2cU8CPhOTaGrs1HRQuAueS7JTT5ZHsHSzYiFPm1leZck7Mc8T4W";
            idr.dex = {
              ingress.gateways = ["public"];
              clients.auth = {
                secret = value "synthetic-upstream-$HOME";
                settings.redirectURIs = ["https://auth.example.test/callback"];
              };
              settings = {
                issuer = "https://login.example.test";
                oauth2 = {
                  skipApprovalScreen = true;
                  passwordConnector = "staff";
                };
                enablePasswordDB = true;
                staticPasswords = [
                  {
                    email = "alice@example.test";
                    username = "alice";
                    userID = "alice-id";
                    hash = config.idr.secrets.alice;
                  }
                ];
                connectors = let
                  ldap = config.idr.ldap-client.provider;
                in [
                  {
                    type = "ldap";
                    id = "staff";
                    name = "Staff";
                    config = {
                      host = "${ldap.host}:${toString ldap.port}";
                      insecureNoSSL = true;
                      inherit (ldap) bindDN;
                      bindPW = ldap.password;
                      userSearch = {
                        baseDN = "ou=users,${ldap.baseDN}";
                        filter = "(!(pwdReset=TRUE))";
                        username = "uid";
                        idAttr = "uid";
                        emailAttr = "mail";
                        nameAttr = "cn";
                      };
                    };
                  }
                ];
              };
            };
          };
        };
      };

      testScript = ''
        ${meshFixture.script}
        ${autheliaFixture.script}
        import base64, hashlib, re, shlex, urllib.parse
        from datetime import timedelta

        auth, login_host = "auth.example.test", "login.example.test"
        application = "${application}"
        verifier = "synthetic-verifier-0123456789-0123456789-0123456789"
        challenge = base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).rstrip(b"=").decode()

        def form(fields):
            return " ".join("--data-urlencode " + shlex.quote(f"{key}={value}") for key, value in fields.items())

        def browse(url, jar, options=""):
            """Follows redirects to a page of either Dex, or out to the application."""
            while (parts := urllib.parse.urlsplit(url)).hostname in (auth, login_host):
                status, _, body = https(parts.hostname, f"{parts.path}?{parts.query}", jar, options=options)
                options = ""
                if status not in (302, 303):
                    assert status == 200, (url, status, body)
                    return url
                found = re.search(r"^location: (\S+)", raw_headers, re.MULTILINE | re.IGNORECASE)
                assert found, raw_headers
                url = urllib.parse.urljoin(url, found.group(1))
            return url

        def sign_in(jar, client):
            """Alice's sign-in at the external provider, up to the code for the application."""
            query = urllib.parse.urlencode({
                "client_id": client, "redirect_uri": application, "response_type": "code", "state": jar,
                "scope": "openid email profile offline_access",
                "code_challenge": challenge, "code_challenge_method": "S256",
            })
            choice = browse(f"https://{auth}/auth?{query}", jar)
            assert choice.startswith(f"https://{login_host}/auth?"), choice
            password = browse(choice + "&connector_id=local", jar)
            done = browse(password, jar, form({"login": "alice@example.test", "password": "password"}))
            assert done.startswith(application + "?"), done
            answer = urllib.parse.parse_qs(urllib.parse.urlsplit(done).query)
            assert answer["state"] == [jar], answer
            return answer["code"][0]

        def token(client, secret, host=auth, **fields):
            user = "--user " + shlex.quote(f"{client}:{secret}")
            status, _, body = https(host, "/token", options=f"{user} {form(fields)}")
            return status, json.loads(body)

        def redeem(client, secret, code):
            status, tokens = token(client, secret, grant_type="authorization_code", code=code,
                                   redirect_uri=application, code_verifier=verifier)
            assert status == 200, tokens
            return tokens

        def verify(tokens, client):
            status, _, keys = https(auth, "/keys")
            assert status == 200, keys
            beta.succeed(f"printf %s {shlex.quote(keys)} > /tmp/keys.json")
            claims = json.loads(beta.succeed(
                f"printf %s {tokens['id_token']} | step crypto jwt verify --jwks /tmp/keys.json --iss https://{auth} --aud {client}"
            ))["payload"]
            assert claims["email"] == "alice@example.test" and claims["email_verified"], claims
            return claims["sub"]

        def grafana():
            """The login that the running application has."""
            client = beta.succeed("systemctl show grafana -P Environment | grep -oP 'CLIENT_ID=\\K\\S+'").strip()
            return client, beta.succeed(inside("cat /run/credentials/grafana.service/secret", "grafana")).strip()

        def serves(count):
            alpha.wait_until_succeeds(
                "test $(curl --silent --unix-socket /run/idr-envoy-ingress/admin http://admin/clusters"
                f" | grep -c '^dex-${id}::.*health_flags::healthy') = {count}", timeout=timedelta(minutes=2))

        with subtest("both replicas start on an empty database and reach the external provider"):
            start_all()
            alpha.wait_for_unit("idr-etcd-rbac-main.service")
            for machine in (alpha, beta):
                machine.wait_until_succeeds("systemctl is-active auth.service", timeout=timedelta(minutes=3))
            beta.wait_for_unit("directory.service")
            serves(2)

        with subtest("the external provider signs Alice in to the application"):
            first = grafana()
            assert first[0] == "grafana", first
            tokens = redeem(*first, sign_in("first", first[0]))
            subject = verify(tokens, first[0])
            code = sign_in("wrong", first[0])
            assert token(first[0], "synthetic-wrong", grant_type="authorization_code", code=code,
                         redirect_uri=application, code_verifier=verifier)[0] == 401
            journals = "".join(journal(machine, "auth.service") for machine in (alpha, beta))
            assert "client_remote_addr=${autheliaFixture.hosts.beta}" in journals, journals

        with subtest("only Dex's public endpoints are open, and its metrics stay private"):
            assert https(auth, "/healthz")[0] == 404
            beta.succeed(inside("curl -gfsS http://[::1]:5558/metrics", "auth") + " | grep '^http_requests_total{'")

        with subtest("a code of one replica is redeemed at the other, with the same signing keys"):
            beta.succeed("systemctl stop auth.service")
            serves(1)
            code = sign_in("moved", first[0])
            beta.succeed("systemctl start auth.service")
            serves(2)
            alpha.succeed("systemctl stop auth.service")
            serves(1)
            verify(redeem(*first, code), first[0])
            verify(tokens, first[0])
            alpha.succeed("systemctl start auth.service")
            serves(2)

        with subtest("the successor signs in before the application switches, and the outgoing login after"):
            successor = ("grafana-b", alpha.succeed("cat ${prepared.path}").strip())
            assert successor[1] != first[1]
            verify(redeem(*successor, sign_in("early", successor[0])), successor[0])

            beta.succeed(
                "systemd-run --unit=visitor --setenv=PATH=$PATH bash -c 'while sleep 0.2; do curl --silent --max-time 10 --output /dev/null"
                " --cacert ${fixtures}/ca.pem --resolve auth.example.test:443:[${autheliaFixture.hosts.alpha}]"
                " --write-out \"%{http_code}\\n\" https://auth.example.test/keys >> /tmp/visits; done'"
            )
            invocation = "systemctl show auth.service -P InvocationID"
            before = {machine: machine.succeed(invocation) for machine in (alpha, beta)}
            switch = "/run/booted-system/specialisation/rotated/bin/switch-to-configuration test"
            alpha.succeed(f"systemd-run --unit=rotate {switch}")
            beta.succeed(switch, timeout=timedelta(minutes=3))
            alpha.wait_until_succeeds("systemctl show rotate -P SubState | grep -x dead", timeout=timedelta(minutes=3))
            serves(2)
            beta.succeed("systemctl stop visitor")
            visits = beta.succeed("sort /tmp/visits | uniq -c").split()
            assert visits[1:] == ["200"] and int(visits[0]) > 50, visits
            for machine in (alpha, beta):
                assert machine.succeed(invocation) != before[machine]

            assert grafana() == successor
            assert verify(redeem(*successor, sign_in("late", successor[0])), successor[0]) == subject
            # This also renews the provider's token, which any later sign-in replaces.
            outgoing = redeem(*first, sign_in("outgoing", first[0]))
            status, renewed = token(*first, grant_type="refresh_token", refresh_token=outgoing["refresh_token"])
            assert status == 200, renewed
            verify(renewed, first[0])

        with subtest("a temporary directory password does not sign in, a fixed one does"):
            def staff(name):
                return token("auth", "synthetic-upstream-$HOME", host=login_host, grant_type="password",
                             username=name, password="carol-password", scope="openid email")

            beta.succeed(inside("${lib.getExe' pkgs.openldap "ldapwhoami"} -x -H ldap://localhost -w carol-password"
                                " -D uid=carol,ou=users,dc=example,dc=test", "provider"))
            status, answer = staff("bob")
            assert status == 200 and "id_token" in answer, answer
            status, answer = staff("carol")
            assert status == 401 and answer["error"] == "access_denied", (status, answer)
      '';
    });
  };
}
