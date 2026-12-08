# An Authelia subpath and a protected application sharing a public authority
# on a nondefault HTTPS port.
top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.authelia-public-url = pkgs.testers.runNixOSTest ({
      autheliaFixture,
      meshFixture,
      ...
    }: let
      inherit (autheliaFixture) autheliaId ingressId psk;
      appId = "555555555555";
      appHost = "${appId}-whoami";
    in {
      imports = [(lib.modules.importApply ./fixture.nix {inherit top;})];
      name = "authelia-public-url";

      nodes = {
        alpha = {nodes, ...}: {
          system.services.ingress = autheliaFixture.ingressWithGlobalAuthzOn 8443 [
            nodes.beta.system.services.auth.idr.envoy.gateways.public.module
            nodes.beta.system.services.whoami.idr.envoy.gateways.public.module
            {
              idr.envoy.resources.routes = [
                {
                  name = "https";
                  virtual_hosts = [
                    {
                      name = appHost;
                      domains = lib.mkForce ["app.example.test:8443"];
                    }
                  ];
                }
              ];
            }
          ];
        };
        beta.system.services.auth = {config, ...}: {
          imports = [top.self.modules.service.authelia autheliaFixture.examples.oidc];
          idr.mesh.id = autheliaId;
          idr.authelia.portalVirtualHost = appHost;
          idr.authelia.secrets = lib.mkForce {
            "identity_providers.oidc.hmac_secret" = autheliaFixture.file "oidc-hmac";
          };
          idr.secrets.storage = autheliaFixture.file "storage-key";
          idr.authelia.settings = {
            storage.encryption_key = config.idr.secrets.storage;
            session.cookies = [
              {
                domain = "example.test";
                authelia_url = lib.mkForce "https://app.example.test:8443/authelia";
              }
            ];
          };
          idr.envoy.gateways.public = {
            id = ingressId;
            inherit psk;
            ingress = {};
          };
        };
        beta.system.services.whoami = {
          imports = [autheliaFixture.whoami];
          idr.mesh.id = appId;
          idr.envoy.gateways.public = {
            id = ingressId;
            inherit psk;
            ingress = {};
          };
        };
      };

      testScript =
        meshFixture.script
        + autheliaFixture.script
        + ''
          start_all()
          alpha.wait_for_unit("idr-etcd-rbac-main.service")
          alpha.succeed("systemctl start ingress.service")
          alpha.wait_for_unit("ingress.service")
          wait_registered(alpha, "ingress")
          beta.wait_for_unit("auth.service")
          wait_registered(beta, "auth")
          beta.wait_for_unit("whoami.service")
          wait_registered(beta, "whoami")
          portal_ready(protected=False, host="app.example.test", port=8443, path="/authelia/api/health")

          def site(path, **kwargs):
              return https("app.example.test", path, port=8443, **kwargs)

          with subtest("the portal and discovery preserve the public port and path"):
              assert site("/authelia/")[0] == 200
              status, _, body = site("/authelia/.well-known/openid-configuration")
              assert status == 200, (status, body)
              metadata = json.loads(body)
              assert metadata["issuer"] == "https://app.example.test:8443/authelia", metadata
              assert metadata["authorization_endpoint"] == metadata["issuer"] + "/api/oidc/authorization", metadata

          with subtest("only the portal path is exempt on the shared host"):
              status, headers, _ = site("/reports", options="--header 'Accept: text/html'")
              assert status == 302 and "location: https://app.example.test:8443/authelia/" in headers, (status, headers)
              assert site("/authelia-other", options="--header 'Accept: application/json'")[0] == 401
              assert site("/authelia/api/firstfactor", jar="alice", data={
                  "username": "alice", "password": "alice-password", "keepMeLoggedIn": False,
              })[0] == 200
              alpha.wait_until_succeeds(
                  "curl --silent --unix-socket /run/idr-envoy-ingress/admin http://admin/clusters"
                  + " | grep -q '^${appHost}::.*::health_flags::healthy$'",
                  timeout=60,
              )
              assert site("/reports", jar="alice")[0] == 200

          with subtest("a unit that fails validation leaves the validator's report to root"):
              dropin = "/run/systemd/system/auth.service.d/90-validation.conf"
              beta.succeed("mkdir -p /run/systemd/system/auth.service.d")
              beta.succeed(f"printf '%s\n' '[Service]' 'Environment=AUTHELIA_THEME=invalid-theme' > {dropin}")
              beta.succeed("systemctl daemon-reload && systemctl restart --no-block auth.service")
              report = "/run/authelia-auth/validation.log"
              beta.wait_until_succeeds(f"grep -q invalid-theme {report}", timeout=60)
              beta.succeed(f"test $(stat -c %a {report}) = 600")
              beta.succeed(f"rm {dropin} && systemctl daemon-reload && systemctl restart auth.service")
              beta.fail(f"test -e {report}")
        '';
    });
  };
}
