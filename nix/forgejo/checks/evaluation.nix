top: {lib, ...}: {
  perSystem = {
    pkgs,
    system,
    ...
  }: let
    service = {imports = [top.self.modules.service.forgejo];};
    cache =
      (evaluate {
        cache = {
          imports = [top.self.modules.service.forgejo-runner-cache];
          idr.mesh.id = "666666666666";
          idr.forgejo-runner-cache = {
            port = 8181;
            secret.exec = "printf cache-secret";
            clients.builds = {
              meshId = runner.idr.mesh.id;
              psk.exec = "printf psk";
            };
          };
        };
      }).system.services.cache;
    runner = {
      imports = [top.self.modules.service.forgejo-runner];
      idr.mesh.id = "555555555555";
      idr.forgejo-runner = {
        url = "https://git.example.test/forge/";
        workerUrl = "https://build.example.test/";
        token.exec = "printf runner-api";
        scope.repository = "acme/site";
        settings.runner.labels.linux.backend = "host";
      };
    };
    evaluate = evaluateWith [];
    evaluateWith = modules: services:
      (top.inputs.nixpkgs.lib.nixosSystem {
        inherit system;
        specialArgs = {inherit (top) inputs;};
        modules = [
          {
            imports = with top.self.modules.nixos; [mesh sops secrets systemd] ++ modules;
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
      builds = {config, ...}: let
        client = config.idr.forgejo-runner-cache-client.builds;
      in {
        imports = [runner cache.idr.forgejo-runner-cache.clients.builds.module];
        idr.forgejo-runner.settings.cache = {
          enabled = true;
          host = "127.0.0.1";
          external_server = client.url;
          inherit (client) secret;
        };
      };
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
        idr.forgejo.users.builder = {
          existingId = 42;
          settings.email = "builder@example.test";
          repositories.tools.actions = {
            variables.channel = "release";
            secrets.publish = {
              path = "/run/publish-token";
              group = "root";
              restartTarget = "publish.target";
              reloadTarget = "publish-reload.target";
            };
          };
        };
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
          organizations.example.repositories.shop.branchProtections = {
            "release/**".required_approvals = 1;
            obsolete = null;
          };
        };
        idr.envoy.gateways.public = {
          id = "cccccccccccc";
          psk.exec = "printf psk";
        };
      };
    };
    monitored = module:
      evaluateWith [(lib.modules.importApply ../../telemetry/checks/collector.nix {inherit top;})] {
        forge.imports = [service module];
      };
    alertRules = config: config.system.services.forge.idr.telemetry.alerts.idr-forgejo.rules or {};
    provisioningTest = let
      sample = metric: labels: values: {
        series = "${metric}{${lib.concatStringsSep ", " (lib.mapAttrsToList (name: value: "${name}=${builtins.toJSON value}") labels)}}";
        inherit values;
      };
      status = machine: extra:
        sample "idr_forgejo_apply_failing" ({
            inherit machine;
            source = "forge";
            endpoint = "files";
          }
          // extra);
      up = machine: endpoint:
        sample "up" {
          inherit machine endpoint;
          source = "forge";
        };
      active = machine: workload:
        sample "idr_mesh_workload_active" {
          inherit machine workload;
          source = "idr-mesh";
          endpoint = "files";
        };
      expect = alertname: summary:
        lib.mapAttrsToList (eval_time: machines: {
          inherit alertname eval_time;
          exp_alerts =
            map (machine: {
              exp_labels = {
                inherit machine;
                source = "forge";
              };
              exp_annotations.summary = "Forgejo forge on ${machine} ${summary}";
            })
            machines;
        });
    in {
      interval = "1m";
      input_series =
        [
          # Serves while its provisioning fails until 15m, and keeps that one
          # success for a day.
          (status "recovers" {} "1x14 0x1500")
          (up "recovers" "forgejo" "1x1515")
          (active "recovers" "forge" "1x1515")
          (active "recovers" "other" "0x30")
          # Standbys, with the last samples of their turn and without a status.
          (status "standby" {} "1x30")
          (up "standby" "forgejo" "1x30")
          (active "standby" "forge" "0x30")
          (up "idle" "forgejo" "1x30")
          (active "idle" "forge" "0x30")
          # One of two series of an instance reports success.
          (status "relabelled" {team = "a";} "0x30")
          (status "relabelled" {team = "b";} "1x30")
          # No web metrics, and no status until 10m.
          (active "starting" "forge" "1x30")
          (up "starting" "files" "1x30")
          (status "starting" {} "_x10 0x20")
          # Its own metrics go to another tenant.
          (active "elsewhere" "forge" "1x30")
          # The same until 4m, when its files target arrives with failing scrapes.
          (active "unscraped" "forge" "1x30")
          (up "unscraped" "files" "_x4 0x26")
          # Outside the mesh. Loses its status at 10m and stops at 21m.
          (up "silent" "forgejo" "1x20 0x10")
          (status "silent" {} "0x9 stale")
          # Only the collector and another service run.
          (up "stopped" "forgejo" "0x30")
          (up "stopped" "files" "1x30")
          (active "stopped" "other" "1x30")
        ]
        # What must neither stand in for a status nor fail for it.
        ++ lib.concatMap (machine: [
          (status machine {source = "other";} "1x30")
          (status machine {endpoint = "other";} "0x30")
        ]) ["recovers" "starting" "silent"];
      alert_rule_test =
        expect "IdrForgejoProvisioningFailing" "keeps failing to apply its declarations or has not finished. Check its journal." {
          "9m" = [];
          "10m" = ["recovers" "relabelled"];
          "14m" = ["recovers" "relabelled"];
          "15m" = ["relabelled"];
          "25h" = [];
        }
        ++ expect "IdrForgejoProvisioningStatusMissing" "runs but does not report whether its declarations are applied. Check its journal and that of idr-telemetry-files." {
          "4m" = [];
          "5m" = ["starting"];
          "8m" = ["starting"];
          "9m" = ["starting" "unscraped"];
          "10m" = ["unscraped"];
          "14m" = ["unscraped"];
          "15m" = ["silent" "unscraped"];
          "20m" = ["silent" "unscraped"];
          "21m" = ["unscraped"];
          "25h" = [];
        };
    };
    tested = monitored {
      idr.mesh.id = "aaaaaaaaaaaa";
      idr.telemetry.alerts.idr-forgejo.tests = [provisioningTest];
    };
    alertVerification =
      lib.findFirst (check: check.name == "idr-telemetry-alerts-promql")
      (throw "A machine that collects must check the alerts of Forgejo.")
      tested.system.checks;
    units = machine.systemd.services;
    cacheSettings = machine.system.services.builds.idr.forgejo-runner.settings.cache;
    job = units."builds-job@".serviceConfig;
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
      builds = {
        imports = [runner];
        idr.forgejo-runner = {
          scope.global = true;
          settings.server.connections = {};
          settings.cache.secret = "plaintext";
        };
      };
      forge = {
        imports = [service];
        idr.mesh.id = "aaaaaaaaaaaa";
        idr.forgejo.users.invalid = {};
        idr.forgejo.users.invalid.repositories.shop.branchProtections.main.rule_name = "other";
        idr.forgejo.egress.gateway = "missing";
        idr.forgejo.organizations.test.repositories.tools = {
          settings.has_actions = false;
          actions.variables = {
            Source = "first";
            SOURCE = "second";
          };
        };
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
    assert lib.elem "publish.target" machine.system.services.second.idr.secrets-restarts;
    assert lib.any (s: lib.hasSuffix ":/run/publish-token" s) units.second.serviceConfig.LoadCredential;
    assert lib.all (text: lib.any (a: !a.assertion && lib.hasInfix text a.message) invalid.assertions)
    ["case-insensitive names" "Enable Actions in Forgejo"];
    assert lib.any (a: !a.assertion && lib.hasInfix "Forgejo users" a.message) invalid.assertions;
    assert lib.any (a: !a.assertion && lib.hasInfix "Forgejo egress" a.message) invalid.assertions;
    assert lib.all (message: lib.any (a: !a.assertion && lib.hasInfix message a.message) invalid.assertions)
    ["Forgejo Runner scope" "settings.server.connections" "Runner cache secret"];
    assert lib.all (a: a.assertion) machine.system.services.builds.assertions;
    assert lib.all (a: a.assertion) cache.assertions;
    assert cache.idr.mesh.peers.${runner.idr.mesh.id}.inbound.cache.port == 8181;
    assert cacheSettings.external_server == "http://666666666666.mesh:8181/";
    assert cacheSettings.secret.path != cache.idr.forgejo-runner-cache.secret.path;
    assert lib.elem cacheSettings.secret.restartTarget machine.system.services.builds.idr.secrets-restarts;
    assert job.DynamicUser && units.builds.serviceConfig.DynamicUser;
    assert job.NetworkNamespacePath == units.builds.serviceConfig.NetworkNamespacePath;
    assert !(job ? LoadCredential);
    assert lib.any (lib.hasPrefix "token:") units.builds.serviceConfig.LoadCredential;
    assert host.domains == ["git.example.test:8443"];
    assert lib.elem "x-login" host.request_headers_to_remove;
    assert (lib.last host.routes).match.prefix == "/forge/";
    assert lib.any (a: !a.assertion && lib.hasInfix "branch protection" a.message) invalid.assertions;
    assert alertRules machine == {};
    assert lib.attrNames (alertRules tested) == ["IdrForgejoProvisioningFailing" "IdrForgejoProvisioningStatusMissing"];
    # Outside the mesh and without web metrics, the rules stay the same.
    assert alertRules (monitored {idr.forgejo.settings.metrics.ENABLED = false;}) == alertRules tested;
      pkgs.runCommand "forgejo-evaluation" {
        launch = machine.system.services.forge.process.argv;
        alerts = alertVerification;
      } ''
        test -x "$launch"
        touch "$out"
      '';
  };
}
