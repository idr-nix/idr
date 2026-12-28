top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.temporal-oidc = pkgs.testers.runNixOSTest ({
      nodes,
      autheliaFixture,
      meshFixture,
      postgresqlFixture,
      ...
    }: let
      inherit (autheliaFixture) fixtures file psk ingressId autheliaId;
      uiId = "77a000000002";
      workerId = "77a000000003";
      temporal = nodes.beta.system.services.temporal;
      workflows = nodes.alpha.system.services.workflows;
      worker = nodes.alpha.system.services.dispatch;
      client = worker.idr.temporal-client.archive;
      cli = lib.getExe' pkgs.pkgsLinux.temporal-cli "temporal";
      host = "workflows.example.test";
      issuer = "https://auth.example.test";
    in {
      name = "temporal-oidc";
      imports = [
        (lib.modules.importApply ./fixture.nix {
          inherit top;
          replicas = false;
        })
        # The PostgreSQL fixture already provides the mesh.
        ({
          lib,
          config,
          meshFixture,
          ...
        }:
          (import ../../authelia/checks/fixture.nix {inherit top;} {inherit lib config meshFixture;}) // {imports = [];})
      ];
      defaults.security.pki.certificateFiles = ["${fixtures}/ca.pem"];

      nodes.alpha.imports = [top.self.modules.nixos.oidc-tokens];
      nodes.alpha.system.services = {
        ingress = autheliaFixture.ingress [
          nodes.beta.system.services.auth.idr.envoy.gateways.public.module
          workflows.idr.envoy.gateways.public.module
          {
            idr.mesh.peers.${uiId}.inbound.https = {
              proto = "tcp";
              port = 443;
            };
            idr.mesh.peers.${workerId} = {
              inherit psk;
              inbound.https = {
                proto = "tcp";
                port = 443;
              };
            };
            idr.mesh.peers.${temporal.idr.mesh.id} = {
              inherit psk;
              inbound.https = {
                proto = "tcp";
                port = 443;
              };
            };
            systemd.service.wantedBy = lib.mkOverride 800 ["multi-user.target"];
          }
        ];
        dispatch = {config, ...}: {
          imports = [
            postgresqlFixture.client
            temporal.idr.temporal.clients.archive.module
            top.self.modules.service.oidc-tokens
          ];
          idr.mesh.peers.${ingressId} = {
            inherit psk;
            names = ["auth.example.test"];
          };
          idr.oidc-tokens.temporal = {
            inherit issuer;
            clientId = "archive-worker";
            grant = "device_code";
            parameters.scope = "openid offline_access profile groups";
            claims.preferred_username = "carol";
            files.token.template = "$ACCESS_TOKEN";
            files.cli.template = ''
              [profile.default.grpc_meta]
              authorization = "Bearer $ACCESS_TOKEN"
            '';
          };
          idr.temporal-client.archive.tokenFile = config.idr.oidc-tokens.temporal.files.token;
        };
        workflows = {config, ...}: {
          imports = [top.self.modules.service.temporal-ui temporal.idr.temporal.clients.ui.module];
          idr.mesh.peers.${ingressId}.names = ["auth.example.test"];
          idr.envoy.gateways.public = {
            id = ingressId;
            inherit psk;
            ingress = {};
          };
          idr.secrets.client = file "tester-client-secret";
          idr.temporal-ui = {
            ingress = {
              gateways = ["public"];
              domain = host;
            };
            settings = {
              temporalGrpcAddress = "dns:///${config.idr.temporal-client.ui.address}";
              defaultNamespace = config.idr.temporal-client.ui.namespace;
              auth = {
                enabled = true;
                providers = [
                  {
                    type = "oidc";
                    providerUrl = issuer;
                    clientId = "workflows";
                    clientSecret = config.idr.secrets.client;
                    callbackUrl = "https://${host}/auth/sso/callback";
                    scopes = ["openid" "profile" "email" "groups"];
                  }
                ];
              };
            };
          };
        };
      };

      nodes.beta.system.services = {
        auth = {config, ...}: let
          common = {
            authorization_policy = "one_factor";
            claims_policy = "workflows";
            audience = ["temporal"];
            requested_audience_mode = "implicit";
            access_token_signed_response_alg = "RS256";
          };
        in {
          imports = [top.self.modules.service.authelia autheliaFixture.examples.oidc];
          idr.mesh.id = autheliaId;
          idr.envoy.gateways.public = {
            id = ingressId;
            inherit psk;
            ingress = {};
          };
          idr.secrets.digest = file "tester-client-digest";
          idr.authelia = {
            users.alice.groups = ["temporal-temporal-system-read"];
            users.bob.groups = ["temporal-archive-read"];
            users.carol.groups = ["temporal-archive-write"];
            settings.identity_providers.oidc = {
              claims_policies.workflows.access_token = ["groups"];
              claims_policies.workflows.id_token = ["preferred_username"];
              clients = [
                (common
                  // workflows.idr.temporal-ui.autheliaClient
                  // {
                    client_secret = config.idr.secrets.digest;
                    consent_mode = "implicit";
                  })
                (common
                  // {
                    client_id = "archive-worker";
                    public = true;
                    grant_types = ["urn:ietf:params:oauth:grant-type:device_code" "refresh_token"];
                    scopes = ["openid" "offline_access" "profile" "groups"];
                    token_endpoint_auth_method = "none";
                  })
              ];
            };
          };
        };
        temporal = {
          idr.mesh.peers.${ingressId} = {
            inherit psk;
            names = ["auth.example.test"];
          };
          idr.temporal = {
            clients.archive = {
              meshId = workerId;
              inherit psk;
              namespace = "archive";
            };
            clients.ui = {
              meshId = uiId;
              inherit psk;
              namespace = "archive";
            };
            provision.namespaces = {
              archive.retention = "72h";
              billing.retention = "72h";
            };
            settings.global.authorization = {
              audience = "temporal";
              jwtKeyProvider = {
                keySourceURIs = ["${issuer}/jwks.json"];
                refreshInterval = "5s";
              };
              permissionsClaimName = "groups";
              permissionsRegex = "^temporal-(?P<namespace>.+)-(?P<role>read|write|admin)$";
            };
          };
        };
      };

      testScript =
        meshFixture.script
        + autheliaFixture.script
        + ''
          import re
          from datetime import timedelta
          from urllib.parse import urlsplit

          host = "${host}"
          namespaces = "/api/v1/namespaces"

          def sign_in(user):
              assert login(user, user, user + "-password")[0] == 200
              assert https(host, "/auth/sso", user)[0] == 302
              for target in ("auth.example.test", host):
                  location = re.search(r"(?im)^location: (.*)$", raw_headers)
                  assert location, raw_headers
                  url = urlsplit(location.group(1))
                  assert url.scheme == "https" and url.hostname == target
                  path = url._replace(scheme="", netloc="").geturl()
                  status, _, body = https(target, path, user)
                  assert status in (302, 303), (status, body)
              # The UI reads the split user cookies and sends both tokens to the API.
              beta.succeed(
                  f"awk '$6 ~ /^user[0-9]+$/ {{part[$6]=$7}} END {{for(i=0;i<length(part);i++) printf \"%s\",part[\"user\" i]}}' /tmp/{user} "
                  "| base64 -d | jq -er '\"Authorization: Bearer \" + .AccessToken, \"Authorization-Extras: \" + .IDToken' "
                  f"> /tmp/{user}.headers"
              )

          def describe(user, name):
              return https(host, namespaces + "/" + name, user, options=f"--header @/tmp/{user}.headers")

          start_all()
          alpha.wait_for_unit("idr-etcd-rbac-main.service")
          portal_ready(protected=False, timeout=timedelta(seconds=120))
          beta.wait_until_succeeds("jq -e .ready /run/idr-mesh-readiness/temporal/status.json", timeout=timedelta(seconds=180))
          alpha.wait_for_unit("workflows.service")
          beta.wait_until_succeeds("curl -fsS --max-time 3 --cacert ${fixtures}/ca.pem "
                                   "--resolve ${host}:443:[${autheliaFixture.hosts.alpha}] https://${host}/api/v1/settings")
          assert https(host, namespaces)[0] == 401

          with subtest("Authelia signs a system reader into Temporal through the UI"):
              sign_in("alice")
              for name in ("archive", "billing"):
                  retry(lambda _: describe("alice", name)[0] == 200, timeout=timedelta(seconds=60))
                  assert json.loads(describe("alice", name)[2])["namespaceInfo"]["name"] == name

          with subtest("the same UI passes a second user's namespace grant to the frontend"):
              sign_in("bob")
              assert describe("bob", "archive")[0] == 200
              assert describe("bob", "billing")[0] == 403

          with subtest("only the worker's OIDC token grants workflow starts in archive"):
              args = "${cli} --address '${client.address}' --command-timeout 15s "
              create = "workflow start --workflow-id archive-42 --type ArchiveRecording --task-queue recordings"
              def start_workflow(namespace, auth=""):
                  return inside(f"{args} --namespace {namespace} {auth} {create} 2>&1", "dispatch")

              alpha.wait_for_unit("dispatch.service")
              groups = alpha.succeed("systemctl show -P SupplementaryGroups dispatch").split()
              assert "${client.tokenFile.group}" in groups
              assert "Request unauthorized" in alpha.fail(start_workflow("archive"))
              told = "systemctl show -P StatusText dispatch-oidc-token-temporal"
              alpha.wait_until_succeeds(told + " | grep -q '^Confirm the code'", timeout=timedelta(seconds=60))
              code = alpha.succeed(told).split()[3]
              assert login("worker", "carol", "carol-password")[0] == 200
              status, _, body = https("auth.example.test", "/api/oidc/consent", "worker",
                  data={"client_id": "archive-worker", "consent": True, "claims": [], "subflow": "device_authorization", "user_code": code})
              assert status == 200, body
              flow = json.loads(body)["data"]["flow_id"]
              assert https("auth.example.test", "/api/oidc/device-authorization", "worker",
                           options=f"--request PUT --data flow_id={flow} --data user_code={code}")[0] == 200
              path = "${worker.idr.oidc-tokens.temporal.files.cli.path}"
              alpha.wait_until_succeeds(f"test -s {path}", timeout=timedelta(seconds=60))
              credentials = f"--config-file {path}"
              alpha.succeed(start_workflow("${client.namespace}", credentials))
              assert "Request unauthorized" in alpha.fail(start_workflow("billing", credentials))
              assert describe("bob", "archive/workflows/archive-42")[0] == 200
        '';
    });
  };
}
