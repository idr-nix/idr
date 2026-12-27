top: {lib, ...}: {
  perSystem = {
    pkgs,
    system,
    ...
  }: let
    service = {imports = [top.self.modules.service.forgejo];};
    evaluate = services:
      (top.inputs.nixpkgs.lib.nixosSystem {
        inherit system;
        specialArgs = {inherit (top) inputs;};
        modules = [
          {
            imports = with top.self.modules.nixos; [mesh sops secrets systemd];
            idr.mesh = {
              enable = true;
              etcd.main = {
                ipv6Prefix = "fd00:1234:5678";
                endpoint = "http://main.etcd.internal:1023";
                username = "mesh";
                password.exec = "printf password";
              };
            };
            system.services = services;
          }
        ];
      }).config;
    machine = evaluate {
      second = {
        imports = [service];
        idr.mesh.id = "bbbbbbbbbbbb";
        idr.mesh.peers.dddddddddddd.names = ["example.com" "auth.example.com" "*.example.org"];
        idr.envoy.gateways.outbound = {
          id = "cccccccccccc";
          psk.exec = "printf psk";
          egress = {
            listeners = [];
            forwardProxy.hostnames = ["codeberg.org" "git.Example.com."];
          };
        };
        idr.forgejo.egress.gateway = "outbound";
        idr.forgejo.egress.webhookGateway = "outbound";
        idr.forgejo.settings.webhook.ALLOWED_HOST_LIST = "codeberg.org";
      };
      forge = {
        imports = [service];
        idr.mesh.id = "aaaaaaaaaaaa";
        idr.forgejo = {
          settings.DEFAULT.APP_NAME = "Example";
          settings.admin.EXTERNAL_USER_DISABLE_FEATURES = "manage_email,manage_ssh_keys";
          settings.server.ROOT_URL = "https://git.example.test:8443/forge/";
          settings.security.REVERSE_PROXY_AUTHENTICATION_USER = "X-Login";
          ingress.gateways = ["public"];
          authSources.login = {
            type = "oauth";
            settings = {
              provider = "openidConnect";
              secret = {
                path = "/run/test-secret";
                group = "root";
                restartTarget = "secret.target";
                reloadTarget = "reload.target";
              };
            };
          };
          organizations.example.owners.groups = ["developers"];
        };
        idr.envoy.gateways.public = {
          id = "cccccccccccc";
          psk.exec = "printf psk";
        };
      };
    };
    units = machine.systemd.services;
    proxied = machine.system.services.second.idr.forgejo.settings;
    ingress =
      (evaluate {
        gateway = {
          imports = [machine.system.services.forge.idr.envoy.gateways.public.module];
          idr.mesh.id = "cccccccccccc";
        };
      }).system.services.gateway;
    hosts = lib.concatMap (table: table.virtual_hosts) ingress.idr.envoy.resources.routes;
    host = lib.findFirst (v: v.name == "forgejo-aaaaaaaaaaaa") null hosts;
    invalid = evaluate {
      forge = {
        imports = [service];
        idr.mesh.id = "aaaaaaaaaaaa";
        idr.forgejo.users.invalid = {};
        idr.forgejo.egress.gateway = "missing";
      };
    };
  in {
    checks.forgejo-evaluation = assert units.forge.serviceConfig.User != units.second.serviceConfig.User;
    assert machine.system.services.forge.idr.forgejo.settings.admin.EXTERNAL_USER_DISABLE_FEATURES == "manage_email,manage_ssh_keys";
    assert !(proxied ? admin.EXTERNAL_USER_DISABLE_FEATURES);
    assert proxied.proxy.PROXY_URL == "http://cccccccccccc.mesh:3128";
    assert proxied.migrations.ALLOWED_DOMAINS == "codeberg.org,git.example.com";
    assert proxied.webhook.ALLOWED_HOST_LIST == "codeberg.org";
    assert units.second.environment.NO_PROXY == "localhost,127.0.0.1,::1,.mesh,auth.example.com,.example.org";
    assert lib.any (s: lib.hasSuffix ":/run/test-secret" s) units.forge.serviceConfig.LoadCredential;
    assert lib.any (a: !a.assertion && lib.hasInfix "Forgejo users" a.message) invalid.assertions;
    assert lib.any (a: !a.assertion && lib.hasInfix "Forgejo egress" a.message) invalid.assertions;
    assert host.domains == ["git.example.test:8443"];
    assert lib.elem "x-login" host.request_headers_to_remove;
    assert (lib.last host.routes).match.prefix == "/forge/";
      pkgs.runCommand "forgejo-evaluation" {launch = machine.system.services.forge.process.argv;} ''
        test -x "$launch"
        touch "$out"
      '';
  };
}
