# Two candidates of one vault behind the ingress, with PostgreSQL and Authelia,
# an organization that follows a team, and the login of a small web service
# that is published there. The test script is the browser: it signs people in
# at the provider and computes their keys, which the server never sees.
top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.vaultwarden = pkgs.testers.runNixOSTest ({
      nodes,
      autheliaFixture,
      meshFixture,
      postgresqlFixture,
      ...
    }: let
      inherit (autheliaFixture) fixtures file ingressId autheliaId;
      inherit (postgresqlFixture) psk value;
      id = "7a0170000001";
      host = "vault.example.test";
      issuer = "auth.example.test";
      password = "alice-password";
      adminToken = "synthetic-vault-admin-token";
      vault = nodes.alpha.system.services.vault;
      controller = nodes.alpha.system.services.vault-team;

      controllerId = "7a0170000002";
      publisherId = "7a0170000003";
      stagingId = "7a0170000004";
      # The declarations name what the server creates in the test, so the test
      # script gives it these IDs.
      organizationId = "7a017000-0000-4000-8000-000000000001";
      accounts = {
        vault-team = "7a017000-0000-4000-8000-000000000002";
        staging-publisher = "7a017000-0000-4000-8000-000000000003";
      };
      # All sign in with the same password at the provider.
      people = ["dana" "bob" "alice"] ++ lib.attrNames accounts;

      gate = "/run/staging-accepts-logins";
      serve = pkgs.writers.writeNu "staging" ''
        while not ("${gate}" | path exists) { sleep 100ms }
        let password = open --raw ($env.CREDENTIALS_DIRECTORY | path join password)
        $"/:tester:($password)\n" | save --force /run/staging/httpd.conf
        exec ${lib.getExe pkgs.busybox} ...["httpd" "-f" "-p" "[::]:8080" "-h" "${pkgs.writeTextDir "index.html" "staging"}" "-c" "/run/staging/httpd.conf"]
      '';
      # What the declarations need to act for an account.
      client = name: {
        idr.mesh.peers.${ingressId} = {
          inherit psk;
          names = [host];
        };
        idr.vaultwarden = {
          server = vault.idr.vaultwarden.client;
          account = {
            id = accounts.${name};
            clientSecret = value "synthetic-key-${name}";
            masterPassword = value "synthetic-master-${name}";
          };
          interval = 5;
        };
        # Their accounts do not exist before the test creates them.
        systemd.service.wantedBy = lib.mkOverride 900 [];
      };
    in {
      name = "vaultwarden";
      extraPythonPackages = p: [p.cryptography];
      imports = [
        (lib.modules.importApply ../../postgresql/checks/fixture.nix {inherit top;})
        (lib.modules.importApply ../../authelia/checks/fixture.nix {
          inherit top;
          withMesh = false;
        })
      ];

      defaults = {config, ...}: {
        imports = [(lib.modules.importApply ../../telemetry/checks/collector.nix {inherit top;})];
        virtualisation.cores = lib.mkForce 4;
        idr.secrets.staging-login = {
          sopsFile = ../../testing/fixtures/runtime-secrets/generated.enc.json;
          format = "json";
          key = "password";
          generate.password = {};
        };
        system.services.vault-team = {
          imports = [
            # The team input belongs to a flake. Here it is an option of the
            # exported module, so that a deployment can change it.
            ({config, ...}: (import ../flake-module.nix (top // {idr-lib = top.idr-lib // {inherit (config) team;};}) {inherit lib;}).flake.modules.service.vaultwarden-organizations)
            (client "vault-team")
          ];
          options.team = lib.mkOption {type = with lib.types; attrsOf (attrsOf anything);};
          config = {
            idr.mesh.id = controllerId;
            team = {
              alice = {
                mail = "Alice@example.test";
                groups = lib.mkDefault ["employees" "staging-access"];
              };
              bob = {
                mail = "bob@example.test";
                groups = lib.mkDefault ["employees"];
              };
            };
            idr.vaultwarden.organizations.acme = {
              id = organizationId;
              apiKey = value "synthetic-key-acme";
              members.groups = ["employees"];
              accounts.staging-publisher.email = "staging-publisher@example.test";
              collections.staging = {
                name = "Staging";
                readers.groups = ["staging-access"];
                publishers = ["staging-publisher"];
              };
            };
          };
        };
        system.services.staging-login = {
          imports = [
            top.self.modules.service.vaultwarden-publications
            (client "staging-publisher")
          ];
          idr.mesh = {
            id = publisherId;
            peers.${stagingId}.psk = psk;
          };
          idr.vaultwarden.publications.staging-web = {
            collection = controller.idr.vaultwarden.organizations.acme.collections.staging.reference;
            login = {
              name = "Staging website";
              username = "tester";
              password = config.idr.secrets.staging-login;
              uris = [{uri = "https://staging.example.test";}];
            };
            verify = [
              (toString (pkgs.writers.writeNu "staging-accepts-login" ''
                let password = open --raw $env.LOGIN_PASSWORD_FILE
                http get --max-time 5sec --user $env.LOGIN_USERNAME --password $password http://${stagingId}.mesh:8080/ | ignore
              ''))
            ];
          };
        };
        security.pki.certificateFiles = ["${fixtures}/ca.pem"];
        system.services.vault = {config, ...}: {
          imports = [
            top.self.modules.service.vaultwarden
            nodes.alpha.system.services.orders.idr.postgresql.clients.vault.module
          ];
          idr.mesh = {
            inherit id;
            singleton.enable = true;
            peers.${ingressId}.names = [issuer];
          };
          idr.envoy.gateways.public = {
            id = ingressId;
            inherit psk;
            ingress.tlsListeners = ["https"];
          };
          idr.secrets = {
            admin = value adminToken;
            client = file "tester-client-secret";
          };
          idr.vaultwarden = {
            domain = "https://${host}";
            ingress.gateways = ["public"];
            postgresql.client = "vault";
            signingKey = file "oidc-jwk.pem";
            settings = {
              ADMIN_TOKEN = config.idr.secrets.admin;
              ORG_CREATION_USERS = "dana@example.test";
              SSO_ENABLED = true;
              SSO_AUTHORITY = "https://${issuer}";
              SSO_CLIENT_ID = "vault";
              SSO_CLIENT_SECRET = config.idr.secrets.client;
            };
          };
        };
      };

      nodes.alpha.system.services = {
        orders = {
          imports = [postgresqlFixture.orders];
          idr.postgresql.clients.vault = {
            meshId = id;
            inherit psk;
          };
        };
        ingress = autheliaFixture.ingress [
          nodes.beta.system.services.auth.idr.envoy.gateways.public.module
          vault.idr.envoy.gateways.public.module
          autheliaFixture.wildcardSni
          {
            idr.mesh.peers = lib.genAttrs [id controllerId publisherId] (_: {
              inherit psk;
              inbound.https = {
                proto = "tcp";
                port = 443;
              };
            });
            systemd.service.wantedBy = lib.mkOverride 800 ["multi-user.target"];
          }
        ];
      };
      # The login changes with the team, on the machine of the web service.
      nodes.beta.specialisation.revised.configuration = {
        idr.secrets.staging-login.sopsFile = lib.mkForce ../../testing/fixtures/runtime-secrets/promoted.enc.json;
        system.services.vault-team.team = {
          alice.groups = ["employees"];
          bob.groups = [];
        };
      };
      nodes.beta.system.services.staging-login.systemd.service.after = ["staging.service"];
      nodes.beta.imports = [({config, ...}: {system.services.staging.idr.secrets.login = config.idr.secrets.staging-login;})];
      nodes.beta.system.services.staging = {config, ...}: {
        idr.mesh = {
          id = stagingId;
          peers.${publisherId} = {
            inherit psk;
            inbound.http = {
              proto = "tcp";
              port = 8080;
            };
          };
        };
        idr.secrets-restarts = [config.idr.secrets.login.restartTarget];
        process.argv = [(toString serve)];
        systemd.service.serviceConfig = {
          DynamicUser = true;
          RuntimeDirectory = "staging";
          LoadCredential = "password:${config.idr.secrets.login.path}";
        };
      };
      nodes.beta.system.services.auth = {config, ...}: {
        imports = [top.self.modules.service.authelia autheliaFixture.examples.oidc];
        idr.mesh.id = autheliaId;
        idr.envoy.gateways.public = {
          id = ingressId;
          inherit psk;
          ingress = {};
        };
        idr.secrets.digest = file "tester-client-digest";
        idr.authelia = {
          users = lib.genAttrs people (name: {
            displayname = lib.mkForce name;
            email = lib.mkForce "${name}@example.test";
            password = lib.mkForce (file "alice-hash");
          });
          settings.identity_providers.oidc.clients = [
            (vault.idr.vaultwarden.oidc.autheliaClient
              // {
                client_secret = config.idr.secrets.digest;
                authorization_policy = "one_factor";
              })
          ];
        };
      };

      testScript = assert vault.idr.vaultwarden.client.verifiesAddresses; ''
        ${meshFixture.script}
        ${autheliaFixture.script}
        import base64
        import hashlib
        import hmac
        import os
        import re
        import shlex
        import uuid
        from datetime import timedelta
        from urllib.parse import parse_qsl, urlencode, urlsplit

        from cryptography.hazmat.primitives import hashes, serialization
        from cryptography.hazmat.primitives.asymmetric import padding, rsa
        from cryptography.hazmat.primitives.ciphers import Cipher, algorithms, modes
        from cryptography.hazmat.primitives.kdf.hkdf import HKDFExpand
        from cryptography.hazmat.primitives.padding import PKCS7

        vault = "${host}"
        issuer = "${issuer}"
        local = "http://[::1]:${toString vault.idr.vaultwarden.port}"
        admin = "curl -gfsS --output /dev/null --cookie-jar /run/admin-cookies --cookie /run/admin-cookies"
        startup = timedelta(seconds=${toString vault.idr.mesh.singleton.healthTimeoutSeconds})

        def b64(data):
            return base64.b64encode(data).decode()

        # Bitwarden's cipher strings of type 2: AES-256-CBC with an HMAC.
        def encrypt(key, data):
            iv, padder = os.urandom(16), PKCS7(128).padder()
            aes = Cipher(algorithms.AES(key[:32]), modes.CBC(iv)).encryptor()
            text = aes.update(padder.update(data) + padder.finalize()) + aes.finalize()
            return f"2.{b64(iv)}|{b64(text)}|{b64(hmac.digest(key[32:], iv + text, 'sha256'))}"

        def decrypt(key, string):
            iv, text, mac = (base64.b64decode(part) for part in string.removeprefix("2.").split("|"))
            assert hmac.compare_digest(mac, hmac.digest(key[32:], iv + text, "sha256"))
            aes, unpadder = Cipher(algorithms.AES(key[:32]), modes.CBC(iv)).decryptor(), PKCS7(128).unpadder()
            return unpadder.update(aes.update(text) + aes.finalize()) + unpadder.finalize()

        # What a client derives from the master password: the hash that it sends
        # and the key that it keeps.
        def master(email, password):
            key = hashlib.pbkdf2_hmac("sha256", password.encode(), email.encode(), 600000)
            stretched = b"".join(HKDFExpand(hashes.SHA256(), 32, info).derive(key) for info in (b"enc", b"mac"))
            return b64(hashlib.pbkdf2_hmac("sha256", key, password.encode(), 1)), stretched

        def key_pair(key):
            private = rsa.generate_private_key(65537, 2048)
            der = private.private_bytes(serialization.Encoding.DER, serialization.PrivateFormat.PKCS8, serialization.NoEncryption())
            public = private.public_key().public_bytes(serialization.Encoding.DER, serialization.PublicFormat.SubjectPublicKeyInfo)
            return {"encryptedPrivateKey": encrypt(key, der), "publicKey": b64(public)}

        def api(path, session=None, data=None, method=None):
            """A request to the vault through the ingress, as (status, JSON or text)."""
            options = f"--request {method or ('GET' if data is None else 'POST')}"
            if session:
                options += f" --header 'Authorization: Bearer {session['access_token']}'"
            status, _, body = https(vault, path, options=options, data=data)
            try:
                return status, json.loads(body)
            except ValueError:
                return status, body

        def token(**fields):
            device = {"device_identifier": str(uuid.uuid4()), "device_name": "check", "device_type": "9"}
            form = urlencode({"client_id": "web", "scope": "api offline_access", **device, **fields})
            status, _, body = https(vault, "/identity/connect/token", options=f"--data {shlex.quote(form)}")
            return status, json.loads(body)

        def follow(url, jar):
            parts = urlsplit(url)
            assert parts.scheme == "https", url
            status, _, body = https(parts.hostname, parts._replace(scheme="", netloc="").geturl(), jar)
            location = re.search(r"(?im)^location: (.*)$", raw_headers)
            assert status in (302, 303, 307) and location, (status, body)
            return location.group(1)

        def parameters(url):
            return dict(parse_qsl(urlsplit(url).query))

        def sign_in(person):
            """A vault session through the provider, as the web vault gets one."""
            assert login(person, person, "${password}")[0] == 200
            verifier = base64.urlsafe_b64encode(os.urandom(48)).decode()
            challenge = base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).decode().rstrip("=")
            url = follow(f"https://{vault}/identity/connect/authorize?" + urlencode({
                "client_id": "web", "redirect_uri": f"https://{vault}/sso-connector.html", "response_type": "code",
                "scope": "api offline_access", "state": "check", "code_challenge": challenge, "code_challenge_method": "S256"}), person)
            url = follow(url, person)
            if urlsplit(url).hostname == issuer:
                flow = {"flow_id": parameters(url)["flow_id"], "client_id": "vault", "consent": True, "claims": []}
                status, _, body = https(issuer, "/api/oidc/consent", person, data=flow)
                assert status == 200, body
                url = follow(json.loads(body)["data"]["redirect_uri"], person)
            url = follow(url, person)
            status, session = token(grant_type="authorization_code", code=parameters(url)["code"], code_verifier=verifier)
            assert status == 200, session
            return session

        def enroll(person, password):
            """Sign in for the first time and choose a master password."""
            session = sign_in(person)
            assert not session.get("Key"), session.keys()
            digest, stretched = master(f"{person}@example.test", password)
            key = os.urandom(64)
            status, body = api("/api/accounts/set-password", session, {
                "masterPasswordHash": digest, "key": encrypt(stretched, key), "keys": key_pair(key), "kdf": 0, "kdfIterations": 600000,
                # The web vault sends this identifier without an organization's own.
                "orgIdentifier": "00000000-01DC-01DC-01DC-000000000000"})
            assert status == 200, body

        def unlock(person, password, session):
            """The person's key, from what the server keeps for them."""
            return decrypt(master(f"{person}@example.test", password)[1], session["Key"])

        def seal(session, key, shared):
            """A shared key that only this person can open."""
            private = serialization.load_der_private_key(decrypt(key, session["PrivateKey"]), None)
            assert isinstance(private, rsa.RSAPrivateKey)
            return "4." + b64(private.public_key().encrypt(shared, padding.OAEP(padding.MGF1(hashes.SHA1()), hashes.SHA1(), None)))

        def unseal(session, key, sealed):
            """A shared key that somebody sealed for this person."""
            private = serialization.load_der_private_key(decrypt(key, session["PrivateKey"]), None)
            assert isinstance(private, rsa.RSAPrivateKey)
            return private.decrypt(base64.b64decode(sealed.removeprefix("4.")), padding.OAEP(padding.MGF1(hashes.SHA1()), hashes.SHA1(), None))

        def visible(session):
            """What a person's client has of the organization after a sync."""
            status, sync = api("/api/sync?excludeDomains=true", session)
            assert status == 200, sync
            return sync["profile"]["organizations"], [item for item in sync["ciphers"] if item["organizationId"]]

        def opened(item, shared):
            """An item's own key and what it encrypts."""
            key = decrypt(shared, item["key"]) if item["key"] else shared
            text = {"name": item["name"], "notes": item["notes"], **{field: item["login"][field] for field in ("username", "password")}}
            return key, {field: string and decrypt(key, string).decode() for field, string in text.items()}

        def sql(statement):
            alpha.succeed(f"idr-postgresql orders -XAtq -v ON_ERROR_STOP=1 -d vault -c {shlex.quote(statement)}")

        def active():
            check = "systemctl is-active --quiet idr-mesh-active@vault.target && jq -e .ready /run/idr-mesh-readiness/vault/status.json"
            return [machine for machine in (alpha, beta) if machine.execute(check)[0] == 0]

        def vault_ready():
            """Until the ingress reaches the active candidate."""
            status = f"curl --silent --fail --max-time 3 --cacert ${fixtures}/ca.pem --resolve {vault}:443:[${autheliaFixture.hosts.alpha}]"
            beta.wait_until_succeeds(f"{status} https://{vault}/api/config", timeout=startup)

        with subtest("one of two candidates serves the vault"):
            start_all()
            alpha.wait_for_unit("idr-etcd-rbac-main.service")
            portal_ready(protected=False, timeout=timedelta(minutes=2))
            retry(lambda _: len(active()) == 1, timeout=timedelta(minutes=3))
            vault_ready()
            owner, = active()
            standby = beta if owner == alpha else alpha
            standby.wait_for_unit("idr-mesh-netns@vault.service")
            standby.fail("systemctl is-active vault.service")

        with subtest("an owner signs in at the provider and chooses a master password"):
            enroll("dana", "synthetic-master-dana")
            dana = sign_in("dana")
            key = unlock("dana", "synthetic-master-dana", dana)
            status, folder = api("/api/folders", dana, {"name": encrypt(key, b"Recovery codes")})
            assert status == 200, folder
            status, refusal = token(grant_type="password", username="dana@example.test", password="any")
            assert (status, refusal["message"]) == (400, "SSO sign-in is required"), refusal
            # Rate limits count each person's own address, not the ingress.
            owner.succeed("journalctl -u vault -o cat | grep -F 'dana@example.test logged in successfully. IP: ${autheliaFixture.hosts.beta}'")

        with subtest("nobody else can register the address of an invited person"):
            shared = os.urandom(64)
            status, organization = api("/api/organizations", dana, {
                "name": "Acme", "billingEmail": "dana@example.test", "collectionName": encrypt(shared, b"Default"), "planType": 0,
                "key": seal(dana, key, shared), "keys": key_pair(shared)})
            assert status == 200, organization
            sql(f"""BEGIN;
                INSERT INTO organizations SELECT '${organizationId}', name, billing_email, private_key, public_key FROM organizations;
                UPDATE users_organizations SET org_uuid = '${organizationId}';
                UPDATE collections SET org_uuid = '${organizationId}';
                DELETE FROM organizations WHERE uuid = '{organization['id']}';
                COMMIT""")
            organization["id"] = "${organizationId}"
            users = f"/api/organizations/{organization['id']}/users"
            invitation = {"emails": ["bob@example.test"], "groups": [], "type": 2, "collections": [], "permissions": {}}
            assert api(users + "/invite", dana, invitation)[0] == 200
            register = "/identity/accounts/register/send-verification-email"
            stranger = {"email": "bob@example.test", "name": "Mallory"}
            for path in (register, register.replace("/accounts", "//accounts"), register.replace("register", "re%67ister")):
                assert api(path, data=stranger)[0] == 404, path
            assert api("/admin")[0] == api("/%61dmin")[0] == 404
            # The server itself would hand out the token to register with.
            owner.succeed(inside(f"curl -gfsS --json '{json.dumps(stranger)}' {local}{register}", "vault"))
            enroll("bob", "synthetic-master-bob")
            joined, = (m for m in api(users, dana)[1]["data"] if m["email"] == "bob@example.test")
            assert joined["status"] == 1, joined
            change = {"newEmail": "carol@example.test", "masterPasswordHash": master("bob@example.test", "synthetic-master-bob")[0]}
            bob = sign_in("bob")
            assert api("/api/accounts/email-token", bob, change)[1]["message"] == "Email change is not allowed."

        def member(person):
            """A member's state, marker and grants, or None."""
            found = [m for m in api(users + "?includeCollections=true", dana)[1]["data"] if m["email"] == f"{person}@example.test"]
            return (found[0]["status"], found[0]["externalId"], [(c["readOnly"], c["manage"]) for c in found[0]["collections"]]) if found else None

        def holders(service, lease):
            return [machine for machine in (alpha, beta) if machine.execute(inside(f"jq -e .held /run/idr-mesh/leases/{lease}.json", service))[0] == 0]

        def metrics(service, command):
            """The numbers of the instance that holds the lease."""
            found = holders(service, f"vaultwarden-{command}")
            if not found:
                return {"failed": 1.0, "passes_total": 0.0}
            lines = found[0].succeed(f"cat /run/vaultwarden-{command}-{service}/metrics.prom").splitlines()
            return {line.split("{")[0].removeprefix(f"idr_vaultwarden_{command}_"): float(line.split()[-1]) for line in lines}

        def staging(password):
            return beta.succeed(inside(f"curl -gsS --output /dev/null --write-out '%{{http_code}}' --user tester:{password} http://[::1]:8080/", "staging"))

        with subtest("an owner enrolls the two service accounts"):
            owner.succeed(inside(f"{admin} --data token=${adminToken} {local}/admin", "vault"))
            for name, account in json.loads('${builtins.toJSON accounts}').items():
                owner.succeed(inside(f"{admin} --json '{json.dumps({'email': f'{name}@example.test'})}' {local}/admin/invite", "vault"))
                sql(f"UPDATE users SET uuid = '{account}', api_key = 'synthetic-key-{name}' WHERE email = '{name}@example.test'")
                enroll(name, f"synthetic-master-{name}")
            sql("INSERT INTO organization_api_key VALUES ('${organizationId}', '${organizationId}', 0, 'synthetic-key-acme', now())")
            assert api(users + "/invite", dana, invitation | {"emails": ["vault-team@example.test"], "type": 1})[0] == 200
            administrator, = (m for m in api(users, dana)[1]["data"] if m["email"] == "vault-team@example.test")
            session = sign_in("vault-team")
            sealed = seal(session, unlock("vault-team", "synthetic-master-vault-team", session), shared)
            assert api(f"{users}/{administrator['id']}/confirm", dana, {"key": sealed})[0] == 200

        with subtest("the declared people become members without anybody's action"):
            for machine in (alpha, beta):
                machine.succeed("systemctl start --no-block vault-team.service")
            retry(lambda _: member("bob") == (2, "idr:bob@example.test", []), timeout=timedelta(minutes=2))
            assert member("alice") == (0, "idr:alice@example.test", [(True, False)]), member("alice")
            assert member("dana")[:2] == (2, None), member("dana")
            retry(lambda _: len(holders("vault-team", "vaultwarden-organizations")) == 1, timeout=timedelta(minutes=1))
            enroll("alice", "synthetic-master-alice")
            retry(lambda _: member("alice") == (2, "idr:alice@example.test", [(True, False)]), timeout=timedelta(minutes=1))
            assert member("staging-publisher") == (2, "idr:staging-publisher@example.test", [(False, False)])

        with subtest("only the group of the collection gets the published login"):
            beta.succeed("touch ${gate}")
            for machine in (alpha, beta):
                machine.succeed("systemctl start --no-block staging-login.service")
            retry(lambda _: len(visible(dana)[1]) == 1, timeout=timedelta(minutes=2))
            alice = sign_in("alice")
            (membership,), (item,) = visible(alice)
            known = unseal(alice, unlock("alice", "synthetic-master-alice", alice), membership["key"])
            _, saved = opened(item, known)
            assert (saved["name"], saved["username"]) == ("Staging website", "tester")
            assert staging(saved["password"]) == "200" and staging("guess") == "401"
            (membership,), items = visible(bob)
            assert membership["status"] == 2 and items == []

        with subtest("nothing to do starts no Bitwarden CLI"):
            units = {"vault-team": "organizations", "staging-login": "publications"}
            retry(lambda _: all(metrics(*unit)["failed"] == 0 for unit in units.items()), timeout=timedelta(minutes=1))
            before = {unit: metrics(*unit) for unit in units.items()}
            retry(lambda _: all(metrics(*unit)["passes_total"] >= before[unit]["passes_total"] + 2 for unit in units.items()), timeout=timedelta(minutes=1))
            for unit, numbers in before.items():
                after = metrics(*unit)
                print(unit, numbers, after)
                assert (after["sessions_total"], after["writes_total"]) == (numbers["sessions_total"], numbers["writes_total"])

        with subtest("alice leaves the group, bob the organization and the login changes in one deployment"):
            own, _ = opened(item, shared)
            note = {field: item[field] for field in ("type", "organizationId", "name", "login", "fields", "key", "favorite", "reprompt")}
            note |= {"notes": encrypt(own, b"Ask Dana before load tests"), "encryptedFor": api("/api/accounts/profile", dana)[1]["id"]}
            assert api(f"/api/ciphers/{item['id']}", dana, note, "PUT")[0] == 200
            beta.succeed("rm ${gate}")
            since = beta.succeed("date +%s").strip()
            beta.succeed("/run/booted-system/specialisation/revised/bin/switch-to-configuration test")
            said = f"journalctl --unit=staging-login --since=@{since} --output=cat | grep -F "
            beta.wait_until_succeeds(said + "'The target does not accept the login yet'", timeout=timedelta(minutes=2))
            shown, = visible(dana)[1]
            assert opened(shown, shared)[1]["password"] == saved["password"]
            retry(lambda _: member("alice") == (2, "idr:alice@example.test", []), timeout=timedelta(minutes=1))
            assert member("bob") == (-1, "idr:revoked:bob@example.test", []) and visible(bob) == ([], [])
            beta.succeed("touch ${gate}")
            beta.wait_until_succeeds(said + "'staging-web: reconciled'", timeout=timedelta(minutes=1))
            started = [int(beta.succeed(f"systemctl show {unit}.service -P ExecMainStartTimestampMonotonic")) for unit in ("staging", "staging-login")]
            assert started == sorted(started), started

            shown, = visible(dana)[1]
            _, current = opened(shown, shared)
            assert shown["id"] == item["id"] and current["notes"] == "Ask Dana before load tests"
            assert current["password"] != saved["password"] and staging(current["password"]) == "200"
            (membership,), items = visible(alice)
            assert membership["status"] == 2 and items == []
            assert staging(saved["password"]) == "401"
            # The other machine still has the previous declarations.
            retry(lambda _: holders("vault-team", "vaultwarden-organizations") == holders("staging-login", "vaultwarden-publications") == [beta],
                  timeout=timedelta(minutes=1))
            assert alpha.succeed("systemctl is-active vault-team.service staging-login.service").split() == ["active", "active"]

        with subtest("a restart returns to the declared settings"):
            def registration_closed():
                return json.loads(owner.succeed(inside(f"curl -gfsS {local}/api/config", "vault")))["settings"]["disableUserRegistration"]

            assert registration_closed()
            owner.succeed(inside(f"{admin} --data token=${adminToken} {local}/admin", "vault"))
            owner.succeed(inside(f"{admin} --json '{json.dumps({'signups_allowed': True, 'sso_only': False})}' {local}/admin/config", "vault"))
            assert not registration_closed()
            owner.succeed("systemctl restart vault.service")
            assert registration_closed()

        with subtest("the same session goes on with the other candidate"):
            owner.succeed("systemctl stop idr-mesh-netns@vault.service")
            retry(lambda _: active() == [standby], timeout=startup)
            vault_ready()
            status, sync = api("/api/sync?excludeDomains=true", dana)
            assert status == 200, sync
            assert [decrypt(key, f["name"]) for f in sync["folders"]] == [b"Recovery codes"]
            assert [o["id"] for o in sync["profile"]["organizations"]] == [organization["id"]]
            status, renewed = token(grant_type="refresh_token", refresh_token=dana["refresh_token"])
            assert status == 200 and api("/api/accounts/profile", renewed)[0] == 200, renewed
      '';
    });
  };
}
