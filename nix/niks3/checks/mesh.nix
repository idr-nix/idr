top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.niks3-mesh = pkgs.testers.runNixOSTest ({
      config,
      nodes,
      autheliaFixture,
      meshFixture,
      ...
    }: let
      inherit (config.node) pkgs;
      inherit (autheliaFixture) autheliaId fixtures hosts ingressId psk;
      cacheId = "777777777777";
      storeId = "888888888888";
      publisherId = "999999999999";
      storePort = 9000;
      cacheURL = "https://cache.example.test";
      storeURL = "http://objects.example.test:${toString storePort}";
      accessKey = "public-fixture-access-key";
      storageKey = "public-fixture-storage-secret";
      adminToken = "public-fixture-cache-admin-token-for-the-mesh-test";
      # libpq's password file escapes `:` and `\`.
      dbPassword = "public-fixture:database\\password";
      signingFile = ./fixtures/signing.enc.json;
      readsSigners = node: lib.any (entry: entry.reader && entry.file == signingFile) node.idr.secrets-sops-files;
      cache = nodes.alpha.system.services.cache.idr.niks3;
      member = key: {
        imports = [top.self.modules.service.niks3];
        idr.mesh = {
          id = cacheId;
          rolling = {
            enable = true;
            drainSeconds = 4;
            admissionTimeoutSeconds = 60;
          };
          healthChecks.ready = {
            intervalSeconds = 1;
            successThreshold = 1;
          };
          peers.${storeId}.psk = meshFixture.secret "psk";
          # The server reaches the issuer through the ingress.
          peers.${ingressId}.names = ["auth.example.test"];
        };
        idr.envoy.gateways.public = {
          id = ingressId;
          inherit psk;
        };
        idr.niks3 = {
          ingress.gateways = ["public"];
          databasePassword = meshFixture.secret "database-password";
          signingKeys.cache = {
            sopsFile = signingFile;
            inherit key;
            generate.nixSigningKey.name = "niks3-mesh-test";
          };
          settings = {
            server-url = cacheURL;
            cache-url = cacheURL;
            enable-read-proxy = true;
            db = "host=/run/postgresql dbname=cache user=cache sslmode=disable";
            s3-endpoint = "${storeId}.mesh:${toString storePort}";
            s3-public-url = storeURL;
            s3-bucket = "mesh-cache";
            s3-access-key = accessKey;
            s3-secret-key-path = meshFixture.secret "storage-key";
            s3-use-ssl = false;
            s3-bucket-lookup = "path";
            s3-region = "us-east-1";
            api-token-path = meshFixture.secret "cache-token";
          };
          # The issuer puts its users' groups into their tokens, and a group
          # may read.
          oidc.providers.team = {
            issuer = "https://auth.example.test";
            jwks_url = "https://auth.example.test/jwks.json";
            audience = "cache";
            ca_file = meshFixture.secret "issuer-ca";
            rules = [
              {
                bound_claims.groups = ["admins"];
                scopes = ["read"];
              }
              {
                bound_claims.client_id = ["builder" "publisher"];
                scopes = ["write"];
              }
            ];
          };
        };
        systemd.service.wantedBy = lib.mkOverride 900 [];
      };
    in {
      imports = [(lib.modules.importApply ../../authelia/checks/fixture.nix {inherit top;})];
      name = "niks3-mesh";
      nodeDefaults.virtualisation.memorySize = lib.mkForce 3072;
      defaults = {
        security.pki.certificateFiles = ["${fixtures}/ca.pem"];
        networking.extraHosts = "${hosts.alpha} cache.example.test objects.example.test";
        environment.systemPackages = [pkgs.awscli2];
        nix.settings.experimental-features = ["nix-command"];
        systemd.tmpfiles.rules = [
          "C /run/mesh-test-secrets/cache-token 0400 root root - ${pkgs.writeText "cache-token" adminToken}"
        ];
      };

      nodes.alpha = {
        config,
        nodes,
        ...
      }: {
        imports = [
          top.self.modules.nixos.oidc-tokens
          (lib.modules.importApply ../../telemetry/checks/collector.nix {inherit top;})
        ];
        services.postgresql = {
          enable = true;
          ensureDatabases = ["cache"];
          ensureUsers = [
            {
              name = "cache";
              ensureDBOwnership = true;
            }
          ];
          authentication = lib.mkOverride 10 ''
            local cache cache scram-sha-256
            local all postgres peer
          '';
        };
        systemd.tmpfiles.rules = [
          "C /run/mesh-test-secrets/database-password 0400 root root - ${pkgs.writeText "database-password" dbPassword}"
          "C /run/mesh-test-secrets/storage-key 0400 root root - ${pkgs.writeText "storage-key" storageKey}"
          "C /run/mesh-test-secrets/issuer-ca 0400 root root - ${fixtures}/ca.pem"
        ];
        system.services.ingress = autheliaFixture.ingress [
          config.system.services.cache.idr.envoy.gateways.public.module
          nodes.beta.system.services.auth.idr.envoy.gateways.public.module
          {
            idr.mesh.peers.${cacheId}.inbound.https = {
              proto = "tcp";
              port = 443;
            };
            idr.mesh.peers.${publisherId} = {
              inherit psk;
              inbound.https = {
                proto = "tcp";
                port = 443;
              };
            };
          }
        ];
        system.services.objects = {
          imports = [top.self.modules.service.mesh];
          idr.network.links.physical.publish.store = {
            proto = "tcp";
            sources = top.idr-lib.allNetworks;
            port = storePort;
          };
          idr.mesh = {
            id = storeId;
            peers.${cacheId} = {
              psk = meshFixture.secret "psk";
              inbound.s3 = {
                proto = "tcp";
                port = storePort;
              };
            };
          };
          process.argv = [(lib.getExe pkgs.rustfs) "--address" "[::]:${toString storePort}" "/var/lib/niks3-test-s3"];
          systemd.service = {
            wantedBy = lib.mkOverride 900 [];
            environment = {
              RUSTFS_ACCESS_KEY = accessKey;
              RUSTFS_SECRET_KEY = storageKey;
              RUSTFS_CONSOLE_ENABLE = "false";
              RUSTFS_OBS_LOG_DIRECTORY = "/var/lib/niks3-test-s3/logs";
            };
            serviceConfig = {
              DynamicUser = true;
              StateDirectory = "niks3-test-s3";
            };
          };
        };
        # Adjacent generations during a rolling deployment.
        system.services.cache = member "before";
        system.services.cache-standby = member "after";
        # A workload with a token of its own, which it reads once, when it
        # starts, and asks the cache for what a writer may see. It reaches
        # both through the ingress.
        system.services.publisher = {config, ...}: let
          token = config.idr.oidc-tokens.cache;
        in {
          imports = [top.self.modules.service.oidc-tokens];
          idr.mesh.id = publisherId;
          idr.mesh.peers.${ingressId} = {
            inherit psk;
            names = ["auth.example.test" "cache.example.test"];
          };
          idr.oidc-tokens.cache = {
            issuer = "https://auth.example.test";
            clientId = "publisher";
            clientSecret = autheliaFixture.file "tester-client-secret";
            files.token.template = "$ACCESS_TOKEN";
          };
          idr.secrets-restarts = [token.files.token.restartTarget];
          process.argv = [
            (pkgs.writers.writeNu "pins" ''
              def main [file: path] {
                let token = open --raw $file | str trim
                print $"pins: (http get --headers {Authorization: $'Bearer ($token)'} ${cacheURL}/api/pins | to json --raw)"
                loop { sleep 1hr }
              }
            '')
            token.files.token.path
          ];
          systemd.service = {
            wantedBy = lib.mkOverride 900 [];
            serviceConfig = {
              DynamicUser = true;
              SupplementaryGroups = [token.group];
            };
          };
        };
      };

      nodes.beta = {config, ...}: {
        imports = with top.self.modules.nixos; [niks3-upload oidc-tokens];
        networking.extraHosts = "${hosts.alpha} auth.example.test";
        environment.systemPackages = [pkgs.niks3 (pkgs.callPackage ../../oidc-tokens/login {})];
        nix.settings = cache.reader;
        # The machine uploads as a client of its own at the issuer.
        idr.oidc-tokens.builder = {
          issuer = "https://auth.example.test";
          clientId = "builder";
          clientSecret = autheliaFixture.file "tester-client-secret";
          files.token.template = "$ACCESS_TOKEN";
        };
        # A user's login that the machine keeps, for Nix to read the cache.
        idr.oidc-tokens.reader = {
          issuer = "https://auth.example.test";
          clientId = "cache";
          grant = "device_code";
          parameters.scope = "openid offline_access groups";
          files.netrc.template = "machine cache.example.test login alice password $ID_TOKEN";
        };
        idr.niks3-upload.targets.fixture = {
          derivationPattern = "-niks3-test-closure[.]drv$";
          settings = {
            server-url = cache.client.url;
            auth-token-path = config.idr.oidc-tokens.builder.files.token;
          };
        };
        # The issuer, with the public client that developers log in to.
        system.services.auth = {config, ...}: {
          imports = [top.self.modules.service.authelia autheliaFixture.examples.oidc];
          idr.secrets.builder-client = autheliaFixture.file "tester-client-digest";
          idr.mesh.id = autheliaId;
          idr.envoy.gateways.public = {
            id = ingressId;
            inherit psk;
            ingress = {};
          };
          idr.authelia.settings.identity_providers.oidc = {
            # A login lasts as long as the client's ID tokens. The publisher's
            # tokens are renewed while the test runs.
            lifespans.custom = {
              cache.id_token = "8 hours";
              publisher.access_token = "40 seconds";
            };
            claims_policies.cache.id_token = ["groups"];
            clients = [
              {
                client_id = "cache";
                public = true;
                authorization_policy = "one_factor";
                grant_types = ["authorization_code" "urn:ietf:params:oauth:grant-type:device_code" "refresh_token"];
                redirect_uris = ["http://127.0.0.1:18581/callback"];
                scopes = ["openid" "offline_access" "groups"];
                require_pkce = true;
                pkce_challenge_method = "S256";
                consent_mode = "implicit";
                token_endpoint_auth_method = "none";
                lifespan = "cache";
                claims_policy = "cache";
              }
              {
                client_id = "builder";
                client_secret = config.idr.secrets.builder-client;
                grant_types = ["client_credentials"];
                audience = ["cache"];
                requested_audience_mode = "implicit";
                access_token_signed_response_alg = "RS256";
                token_endpoint_auth_method = "client_secret_basic";
              }
              {
                client_id = "publisher";
                client_secret = config.idr.secrets.builder-client;
                grant_types = ["client_credentials"];
                audience = ["cache"];
                requested_audience_mode = "implicit";
                access_token_signed_response_alg = "RS256";
                token_endpoint_auth_method = "client_secret_basic";
                lifespan = "publisher";
              }
            ];
          };
        };
      };

      testScript = assert readsSigners nodes.alpha && !(readsSigners nodes.beta);
        meshFixture.script
        + autheliaFixture.script
        + ''
          from shlex import quote
          from urllib.parse import urlsplit
          import base64
          import re
          import time

          setup_mesh()
          alpha.wait_for_unit("postgresql.service")
          sql = "ALTER ROLE cache PASSWORD '" + ${builtins.toJSON dbPassword} + "';"
          alpha.succeed(f"runuser -u postgres -- psql --no-psqlrc -c {quote(sql)}")
          alpha.succeed("systemctl start objects.service ingress.service")
          wait_registered(alpha, "objects")
          beta.wait_until_succeeds("curl --silent --fail ${storeURL}/health")
          s3 = (
              "AWS_ACCESS_KEY_ID=${accessKey} AWS_SECRET_ACCESS_KEY=${storageKey} AWS_DEFAULT_REGION=us-east-1 "
              "aws --endpoint-url ${storeURL} s3api"
          )
          beta.succeed(s3 + " create-bucket --bucket mesh-cache")

          # The server starts without the issuer: it asks for the keys when a
          # token arrives.
          beta.succeed("systemctl stop auth.service")
          def start_cache(name):
              alpha.succeed(f"systemctl start --no-block {name}.service")
              alpha.wait_until_succeeds(f"systemctl is-active --quiet {name}.service", timeout=90)
              wait_registered(alpha, name)

          start_cache("cache")
          beta.succeed("systemctl start auth.service")
          portal_ready(protected=False)

          def status(path, *options):
              args = ["curl", "--silent", "--output", "/dev/null", "--write-out", "%{http_code}", *options, "${cacheURL}" + path]
              return beta.succeed(" ".join(map(quote, args))).strip()

          token = ["--header", "Authorization: Bearer ${adminToken}"]

          # The gateway serves the cache, which asks readers for a credential,
          # and keeps the server's internal paths to the mesh.
          beta.wait_until_succeeds("test $(curl --silent --output /dev/null --write-out '%{http_code}' ${cacheURL}/nix-cache-info) = 401")
          assert status("/nix-cache-info", *token) == "200"
          assert status("/metrics", *token) == "404"
          assert status("/api/cache-stats", *token) == "404"
          alpha.wait_for_unit("telemetry-collector.service")
          metrics = "${nodes.alpha.system.services.telemetry-collector.idr.telemetry.collector.inventory.sources.cache.metrics.niks3.address}"
          alpha.wait_until_succeeds(inside(f"curl --silent --fail http://{metrics}/metrics | grep go_goroutines > /dev/null", "telemetry-collector"), timeout=30)
          for name in ("cache", "cache-standby"):
              alpha.succeed(f"systemctl is-active {name}-gc.timer")

          # A build that the uploader's target selects reaches the cache by
          # itself. The builder sends the files to S3 under its published
          # name, and the server reaches the bucket through the mesh.
          beta.succeed("printf 'mesh binary cache fixture\\n' > /tmp/result")
          dependency = beta.succeed("nix store add-file /tmp/result").strip()
          expression = (
              "{ generation }: builtins.derivation { inherit generation; name = \"niks3-test-closure\"; system = builtins.currentSystem; "
              "builder = builtins.storePath \"${pkgs.bash}\" + \"/bin/bash\"; dependency = builtins.storePath "
              + json.dumps(dependency)
              + "; args = [ \"-c\" \"printf '%s\\\\n' \\\"$dependency\\\" > \\\"$out\\\"\" ]; }"
          )

          def read_entry(path):
              narinfo = "/" + path.split("/")[-1].split("-", 1)[0] + ".narinfo"
              return "curl --silent --fail --header 'Authorization: Bearer ${adminToken}' ${cacheURL}" + narinfo

          def build(generation):
              path = beta.succeed(f"nix-build --option substitute false --argstr generation {generation} --no-out-link --expr " + quote(expression)).strip()
              beta.wait_until_succeeds(read_entry(path) + f" | grep '^Sig: niks3-mesh-test-{generation}:'", timeout=60)
              return path

          store_path = build(1)
          # The path can be readable shortly before its commit is counted.
          scrape = inside(f"curl --silent --fail http://{metrics}/metrics", "telemetry-collector")
          committed = r'^niks3_http_requests_total\{method="POST",route="POST /api/(pushes|pending_closures)/\{id\}/complete",status="204"\} [1-9]'
          alpha.wait_until_succeeds(f"{scrape} | grep -E {quote(committed)}", timeout=30)
          samples = dict(line.rsplit(" ", 1) for line in alpha.succeed(scrape).splitlines() if line.startswith("niks3_"))
          for name in ("niks3_commit_duration_seconds_count", "niks3_commit_objects_total", "niks3_db_connections_max"):
              assert float(samples[name]) > 0, name
          assert {"niks3_db_connections_in_use", "niks3_pending_closures"} <= samples.keys()
          start_cache("cache-standby")
          alpha.succeed("systemctl stop cache.service")
          promoted = build(2)
          start_cache("cache")

          # A workload gets a token of its own from the issuer, which it
          # reaches over the mesh, and starts once the token is there: once,
          # as root, told of the token, leaves it running.
          published = "/run/publisher-oidc-token-cache/token"
          record = "/run/publisher-oidc-token-cache/.renewed"
          starts = "journalctl --unit=publisher.service MESSAGE_ID=7d4958e842da4a758f6c1cdc7b36dcc5 --output=cat | wc -l"
          listed = "journalctl --unit=publisher.service --output=cat | grep -c '^pins: '"
          told = "systemctl show --property=ExecMainExitTimestampMonotonic --value publisher-oidc-renewed-cache.service"

          def settled(before):
              """Until root has told the publisher of a token since `before`, and the publisher has no job left."""
              alpha.wait_until_succeeds(f"test $({told}) != {before} && test -z \"$(systemctl list-jobs --no-legend publisher.service)\"", timeout=30)

          def started(count):
              assert alpha.succeed(starts).strip() == str(count)
              alpha.wait_until_succeeds(f"test $({listed}) = {count}", timeout=30)

          before = alpha.succeed(told).strip()
          alpha.succeed("systemctl start publisher.service")
          alpha.succeed(f"test -s {published}")
          settled(before)
          started(1)
          # Its restart leaves the token's unit running.
          invocation_of = "systemctl show --property=InvocationID --value {}.service"
          renewing = alpha.succeed(invocation_of.format("publisher-oidc-token-cache")).strip()
          alpha.succeed("systemctl restart publisher.service")
          assert alpha.succeed(invocation_of.format("publisher-oidc-token-cache")).strip() == renewing
          started(2)
          # The token's unit stops with it, as in a deployment, and starts
          # again with the token of the files, which it renews when that is
          # due. The renewal restarts the publisher.
          first = alpha.succeed(f"cat {published}")
          due = int(alpha.succeed(f"jq .renew_at {record}"))
          alpha.succeed("systemctl stop publisher.service")
          alpha.wait_until_fails("systemctl is-active --quiet publisher-oidc-token-cache.service")
          alpha.succeed("systemctl start publisher.service")
          started(3)
          before = alpha.succeed(told).strip()
          alpha.wait_until_succeeds(f"test \"$(cat {published})\" != {quote(first)}", timeout=60)
          renewed = alpha.succeed(f"cat {published}")
          # The clocks of the two machines may differ a little.
          assert json.loads(base64.urlsafe_b64decode(renewed.split(".")[1] + "=="))["iat"] >= due - 5
          settled(before)
          started(4)
          alpha.succeed("systemctl stop publisher.service")

          # A developer logs in: the command prints the issuer's address, the
          # browser signs in there and is sent back to the command, which puts
          # the token in the netrc file.
          assert login("alice", "alice", "alice-password")[0] == 200
          beta.succeed("install -d -m 0700 /run/cache-login")
          tool = beta.succeed("command -v idr-oidc-login").strip() + " --issuer https://auth.example.test --client-id cache --scope groups --no-browser "
          command = tool + "--host cache.example.test --netrc-file "

          def log_in(unit, netrc, run, deliver, user="alice"):
              prompt = f"/run/cache-login/{unit}.prompt"
              beta.succeed(f"systemd-run --unit={unit} -p StandardError=truncate:{prompt} " + run)
              beta.wait_until_succeeds(f"grep -q '^https://' {prompt}", timeout=30)
              address = beta.succeed(f"grep '^https://' {prompt}").strip()
              sent, _, _ = https("auth.example.test", urlsplit(address)._replace(scheme="", netloc="").geturl(), user)
              assert sent in (302, 303), sent
              answer = re.search(r"^location: (\S+)", raw_headers, re.IGNORECASE | re.MULTILINE)
              assert answer is not None and answer.group(1).startswith("http://127.0.0.1:18581/callback?"), raw_headers
              deliver(answer.group(1))
              try:
                  beta.wait_until_succeeds(f"test -s {netrc}", timeout=30)
              except Exception:
                  print(beta.succeed(f"cat {prompt}"))
                  raise

          log_in("cache-login", "/run/cache-login/netrc", command + "/run/cache-login/netrc",
                 lambda answer: beta.succeed("curl --silent --fail " + quote(answer)))
          beta.succeed("test $(stat -c %a /run/cache-login/netrc) = 600")
          netrc = ["--netrc-file", "/run/cache-login/netrc"]
          assert status("/nix-cache-info", *netrc) == "200"
          # The login reads and may not write.
          assert status("/api/pins", *netrc) == "403"
          # It lasts as long as the issuer makes the client's ID tokens.
          token = beta.succeed("awk '{print $6}' /run/cache-login/netrc").strip()
          claims = json.loads(base64.urlsafe_b64decode(token.split(".")[1] + "=="))
          assert claims["exp"] - claims["iat"] == 8 * 3600, claims
          assert "admins" in claims["groups"], claims

          # The machine keeps a login of hers too: she confirms its code once,
          # and it reads the cache with the tokens that it then renews itself.
          kept = "/run/idr-oidc-token-reader/netrc"
          told = beta.succeed("systemctl show --property=StatusText --value idr-oidc-token-reader.service")
          asked = re.search(r"Confirm the code (\S+) at ", told)
          assert asked is not None, told
          sent, _, answer = https("auth.example.test", "/api/oidc/consent", "alice",
                                  data={"client_id": "cache", "consent": True, "claims": [], "subflow": "device_authorization", "user_code": asked.group(1)})
          assert sent == 200, answer
          flow = json.loads(answer)["data"]["flow_id"]
          assert https("auth.example.test", "/api/oidc/device-authorization", "alice", options=f"--request PUT --data flow_id={flow} --data user_code={asked.group(1)}")[0] == 200
          beta.wait_until_succeeds(f"test -s {kept}", timeout=30)
          assert status("/nix-cache-info", "--netrc-file", kept) == "200"
          first = beta.succeed(f"cat {kept}")
          beta.succeed("systemctl restart idr-oidc-token-reader.service")
          beta.wait_until_succeeds(f"test \"$(cat {kept})\" != {quote(first)}", timeout=30)
          assert status("/nix-cache-info", "--netrc-file", kept) == "200"

          # Another group's member logs in as well, with the issuer's code in
          # a browser that need not reach the command, and takes the tokens as
          # JSON. The cache refuses him.
          assert login("bob", "bob", "bob-password")[0] == 200
          beta.succeed("systemd-run --unit=cache-login-bob -p StandardOutput=truncate:/run/cache-login/bob.json "
                       + "-p StandardError=truncate:/run/cache-login/bob.prompt " + tool + "--device --json")
          beta.wait_until_succeeds("grep -q 'confirm the code' /run/cache-login/bob.prompt", timeout=30)
          shown = re.search(r"^(https://auth\.example\.test/\S+)\n\nand confirm the code (\S+)", beta.succeed("cat /run/cache-login/bob.prompt"), re.MULTILINE)
          assert shown is not None
          # The issuer's page at that address confirms the code so.
          code = shown.group(2)
          sent, _, answer = https("auth.example.test", "/api/oidc/consent", "bob",
                                  data={"client_id": "cache", "consent": True, "claims": [], "subflow": "device_authorization", "user_code": code})
          assert sent == 200, answer
          flow = json.loads(answer)["data"]["flow_id"]
          assert https("auth.example.test", "/api/oidc/device-authorization", "bob", options=f"--request PUT --data flow_id={flow} --data user_code={code}")[0] == 200
          beta.wait_until_succeeds("test -s /run/cache-login/bob.json", timeout=30)
          bob = json.loads(beta.succeed("cat /run/cache-login/bob.json"))
          assert bob["issuer"] == "https://auth.example.test" and bob["client_id"] == "cache", bob
          # The client's ID tokens outlast its access tokens.
          assert bob["id_token_expires_at"] > bob["expires_at"], bob
          beta.succeed("printf 'machine cache.example.test login bob password %s\\n' " + quote(bob["id_token"]) + " > /run/cache-login/bob")
          assert status("/nix-cache-info", "--netrc-file", "/run/cache-login/bob") == "401"

          # A browser that cannot reach the command, whose port another
          # program has here: the developer pastes the address that the
          # issuer sent the browser to.
          beta.succeed("systemd-run --unit=port-holder $(command -v systemd-socket-activate) --listen=127.0.0.1:18581 cat")
          beta.wait_until_succeeds("ss --listening --tcp --numeric | grep -q 127.0.0.1:18581")
          beta.succeed("touch /run/cache-login/paste")
          # A transient unit's PATH has no coreutils.
          tail = beta.succeed("command -v tail").strip()
          piped = tail + " --lines=+1 --follow /run/cache-login/paste | " + command + "/run/cache-login/pasted"
          log_in("cache-login-pasted", "/run/cache-login/pasted", "$(command -v bash) -c " + quote(piped),
                 lambda answer: beta.succeed("printf '%s\\n' " + quote(answer) + " >> /run/cache-login/paste"))
          beta.succeed("grep -q 'Not listening for the browser' /run/cache-login/cache-login-pasted.prompt")
          assert status("/nix-cache-info", "--netrc-file", "/run/cache-login/pasted") == "200"
          beta.succeed("systemctl stop port-holder.service")

          # The reader still runs its pre-rotation configuration.
          beta.succeed("nix config show substituters | grep -F '${cacheURL}'")
          copy = (
              "nix --option netrc-file /run/cache-login/netrc copy "
              "--to 'local?root=/tmp/cache-test-store' --from ${cache.client.cacheUrl} "
          )
          paths = store_path + " " + promoted
          beta.succeed(copy + paths)
          beta.succeed("nix store verify --store 'local?root=/tmp/cache-test-store' --sigs-needed 1 " + paths)
          beta.succeed("test \"$(cat /tmp/cache-test-store" + store_path + ")\" = " + quote(dependency))
          beta.succeed("cat /tmp/cache-test-store" + dependency + " | grep 'mesh binary cache fixture'")

          # Pushes and reads while one of the two members restarts, which
          # drains before it stops, until it is back.
          cache_scope = scope + "${cacheId}/health/"
          ready = admin + f"get {cache_scope} --prefix --print-value-only | jq -es 'length == 2 and all(.state == \"ready\")'"
          alpha.wait_until_succeeds(ready, timeout=90)
          invocation = alpha.succeed("systemctl show cache.service -p InvocationID --value").strip()
          alpha.succeed("systemctl --no-block restart cache.service")
          deadline = time.monotonic() + 90
          back = False
          while not back:
              assert time.monotonic() < deadline
              back = alpha.execute(f"test $(systemctl show cache.service -p InvocationID --value) != {invocation} && {ready}")[0] == 0
              beta.succeed("date +'artifact during rolling restart at %s.%N' > /tmp/rolling-output")
              pushed = beta.succeed("nix store add-file /tmp/rolling-output").strip()
              beta.succeed(
                  "niks3 push --retry-timeout 30s --server-url ${cacheURL} "
                  "--auth-token-path /run/mesh-test-secrets/cache-token " + pushed
              )
              beta.succeed(copy + pushed)
          alpha.succeed("systemctl is-active cache-standby.service")

          alpha.fail("systemctl show cache.service -p ExecStart | grep -F " + quote(${builtins.toJSON dbPassword}))
          alpha.fail("journalctl -b -u cache.service --output=cat | grep -F '${storageKey}'")

          with subtest("only the lease holder collects, and another replica takes over"):
              lease = "jq -e '.held and .until > now' /run/idr-mesh/leases/gc.json"

              def gc_state(name):
                  """The successful runs and the time of the last one."""
                  text = alpha.succeed(inside("curl -gfsS http://[::1]:5751/metrics", name))
                  runs = re.search(r'^niks3_gc_runs_total\{result="succeeded"\} (\d+)$', text, re.MULTILINE)
                  last = re.search(r"^niks3_gc_last_run_timestamp_seconds (\S+)$", text, re.MULTILINE)
                  assert last is not None
                  return int(runs.group(1)) if runs else 0, float(last.group(1))

              def collected(name, before):
                  runs, last = gc_state(name)
                  assert runs == before[0] + 1 and last > before[1], (before, runs, last)

              holder, other = "cache", "cache-standby"
              alpha.wait_until_succeeds(inside(lease, holder) + " || " + inside(lease, other), timeout=30)
              if alpha.execute(inside(lease, holder))[0] != 0:
                  holder, other = other, holder
              before = gc_state(holder), gc_state(other)
              alpha.succeed("systemctl start cache-gc.service cache-standby-gc.service")
              collected(holder, before[0])
              assert gc_state(other) == before[1]

              alpha.succeed(f"systemctl stop {holder}.service")
              alpha.wait_until_succeeds(inside(lease, other), timeout=30)
              alpha.succeed(f"systemctl start {other}-gc.service")
              collected(other, before[1])
              beta.wait_until_succeeds(read_entry(store_path), timeout=30)
        '';
    });
  };
}
