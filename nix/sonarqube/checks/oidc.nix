top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.sonarqube-oidc = pkgs.testers.runNixOSTest ({
      nodes,
      autheliaFixture,
      postgresqlFixture,
      meshFixture,
      sonarFixture,
      ...
    }: let
      inherit (autheliaFixture) file fixtures psk autheliaId ingressId;
      domain = "quality.example.test";
      scannerId = "770a00000003";
      quality = nodes.beta.system.services.quality;
      scanner = nodes.alpha.system.services.runner.idr.sonarqube-scanner.checkout;
    in {
      name = "sonarqube-oidc";
      imports = [
        (lib.modules.importApply ./fixture.nix {
          inherit top;
          ha = false;
        })
        # Both fixtures use the same mesh.
        ({
          lib,
          config,
          meshFixture,
          ...
        }:
          (import ../../authelia/checks/fixture.nix {inherit top;} {inherit lib config meshFixture;}) // {imports = [];})
      ];

      nodes.alpha.system.services = {
        ingress = autheliaFixture.ingress [
          nodes.beta.system.services.auth.idr.envoy.gateways.public.module
          autheliaFixture.wildcardSni
          quality.idr.envoy.gateways.public.module
          {systemd.service.wantedBy = lib.mkOverride 800 ["multi-user.target"];}
        ];
        runner = {
          imports = [postgresqlFixture.client quality.idr.sonarqube.scanners.checkout.module];
          idr.mesh.id = scannerId;
        };
      };

      nodes.beta.virtualisation.cores = lib.mkForce 4;
      nodes.beta.system.services = {
        auth = {config, ...}: {
          imports = [top.self.modules.service.authelia autheliaFixture.examples.oidc];
          idr.mesh.id = autheliaId;
          idr.envoy.gateways.public = {
            id = ingressId;
            inherit psk;
            ingress = {};
          };
          idr.secrets.digest = file "tester-client-digest";
          idr.authelia = {
            users.alice.groups = ["engineers" "release"];
            settings.identity_providers.oidc = {
              claims_policies.quality.id_token = ["preferred_username" "name" "email" "groups"];
              clients = [
                (quality.idr.sonarqube.ingress.autheliaClient
                  // {
                    client_secret = config.idr.secrets.digest;
                    authorization_policy = "one_factor";
                    claims_policy = "quality";
                    consent_mode = "implicit";
                  })
              ];
            };
          };
        };
        quality = {
          idr.envoy.gateways.public = {
            id = ingressId;
            inherit psk;
            ingress.tlsListeners = ["https"];
          };
          idr.sonarqube = {
            ingress = {
              gateways = ["public"];
              inherit domain;
              oidc = {
                issuer = "https://auth.example.test";
                clientId = "quality";
                clientSecret = file "tester-client-secret";
                cookieSecret = file "agentgateway-cookie";
                caBundle = "${fixtures}/ca.pem";
                groups = ["engineers" "release"];
              };
            };
            scanners.checkout = {
              meshId = scannerId;
              inherit psk;
            };
            provision = {
              groups = {
                admins = {};
                engineers = {};
                release = {};
              };
              projects.checkout.permissions.groups = {
                engineers = ["user"];
                release = ["scan"];
                sonar-users = [];
              };
            };
          };
        };
      };
      nodes.beta.specialisation.revoke.configuration.system.services.auth.idr.authelia.users.alice.groups = lib.mkForce ["admins"];

      testScript =
        meshFixture.script
        + autheliaFixture.script
        + sonarFixture.script
        + ''
          from datetime import timedelta

          host = "${domain}"
          project = "/api/components/show?component=checkout"
          current_user = "/api/users/current"

          def sign_in():
              assert login("browser", "alice", "alice-password")[0] == 200
              status, headers, body = https(host, current_user, "browser",
                  options="--location --max-redirs 4 --resolve auth.example.test:443:[${autheliaFixture.hosts.alpha}]")
              assert status == 200, (status, body)
              assert f"location: https://{host}/oauth/callback" in headers
              user = json.loads(body)
              assert user["login"] == "alice" and user["email"] == "alice@example.test", user
              return set(user["groups"])

          def user_token(action, fields=""):
              csrf = beta.succeed("""awk '$6 == "XSRF-TOKEN" {print $7}' /tmp/browser""").strip()
              assert csrf
              return https(host, "/api/user_tokens/" + action, "browser",
                  options=f"--header 'X-XSRF-TOKEN: {csrf}' --data 'name=runner{fields}'")

          def scan_status(token=None):
              auth = f"-H 'Authorization: Bearer {token}'" if token else ""
              return alpha.succeed(inside(
                  f"curl -sS --max-time 10 -o /dev/null -w '%{{http_code}}' {auth} ${scanner.url}/api/v2/analysis/version",
                  "runner")).strip()

          start_all()
          alpha.wait_for_unit("idr-etcd-rbac-main.service")
          portal_ready(protected=False)
          beta.wait_for_unit("quality.service")
          beta.wait_for_unit("quality-access.service")
          wait_registered(beta, "quality")
          beta.wait_until_succeeds(admin_command("/api/permissions/groups?projectKey=checkout")
              + """ | jq -e '.groups[] | select(.name == "release") | .permissions | index("scan")'""", timeout=timedelta(minutes=1))
          alpha.wait_until_succeeds("curl -s --unix-socket /run/idr-envoy-ingress/admin http://admin/clusters "
              "| grep '^${sonarFixture.id}-sonarqube::.*health_flags::healthy'", timeout=timedelta(minutes=1))

          with subtest("Authelia signs Alice in and only the declared groups reach SonarQube"):
              assert https(host, current_user)[0] == 302
              assert sign_in() == {"engineers", "release", "sonar-users"}
              assert https(host, project, "browser")[0] == 200

          with subtest("Alice grants and revokes a project token for the private scanner endpoint"):
              alpha.wait_for_unit("runner.service")
              wait_registered(alpha, "runner")
              assert scan_status() == "401"
              status, _, body = user_token("generate", "&type=PROJECT_ANALYSIS_TOKEN&projectKey=checkout")
              assert status == 200, body
              token = json.loads(body)["token"]
              assert scan_status(token) == "200"
              assert user_token("revoke")[0] == 204
              assert scan_status(token) == "401"

          with subtest("dropping both groups at the issuer takes effect on the next sign-in"):
              beta.succeed("/run/booted-system/specialisation/revoke/bin/switch-to-configuration test")
              portal_ready(protected=False)
              assert sign_in() == {"sonar-users"}
              assert https(host, project, "browser")[0] == 403
        '';
    });
  };
}
