# What idr.alertmanager becomes, and the mistakes that evaluation refuses.
# Evaluated only, but for amtool's check of the configuration, which passes
# for the one that the machines run and fails the build of a broken one.
top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    inherit (pkgs.pkgsLinux.stdenv.hostPlatform) system;
    machine = modules:
      (top.inputs.nixpkgs.lib.nixosSystem {
        inherit system;
        specialArgs = {inherit (top) inputs;};
        modules =
          [
            {
              imports = builtins.attrValues {inherit (top.self.modules.nixos) mesh sops secrets systemd telemetry;};
              boot.loader.grub.enable = false;
              fileSystems."/" = {
                device = "none";
                fsType = "tmpfs";
              };
              system.stateVersion = "26.11";
              networking.hostName = "alerting";
              idr.mesh = {
                enable = true;
                etcd.main = {
                  ipv6Prefix = "fd00:1234:5678";
                  endpoint = "http://main.etcd.internal:1023";
                  username = "mesh";
                  password.exec = "printf password";
                };
              };
            }
          ]
          ++ modules;
      })
      .config;
    failed = service: map (assertion: assertion.message) (lib.filter (assertion: !assertion.assertion) service.assertions);
    refuses = service: text: lib.any (lib.hasInfix text) (failed service);

    # Secret bytes that must never reach the store.
    marker = "synthetic-webhook-never-in-the-store";
    alertmanagerId = "aaaaaaaaaaaa";
    grafanaId = "9a9a9a9a9a9a";
    alloyId = "cccccccccccc";
    mimirId = "2b2b2b2b2b2b";

    # A ruler, which sends alerts to Alertmanager, and Grafana, whose data
    # source shows them: their modules open Alertmanager's port to them.
    mimir = {
      imports = [top.self.modules.service.mimir];
      idr.mesh.id = mimirId;
      idr.mimir.alertmanager = {
        id = alertmanagerId;
        psk.exec = "printf psk";
      };
    };
    grafana = {config, ...}: {
      imports = [top.self.modules.service.grafana];
      idr.mesh.id = grafanaId;
      idr.secrets.secret-key.exec = "printf key";
      idr.grafana = {
        settings.security = {
          secret_key = config.idr.secrets.secret-key;
          disable_initial_admin_creation = true;
        };
        datasources.alerts = {
          kind = "alertmanager";
          id = alertmanagerId;
          psk.exec = "printf psk";
        };
      };
    };
    collector = {
      imports = [top.self.modules.service.alloy];
      idr.mesh.id = alloyId;
    };
    alerting = extra:
      machine [
        {imports = [top.self.modules.nixos.alloy];}
        ({config, ...}: {
          system.services = {
            inherit grafana mimir;
            alloy = collector;
            alertmanager = {
              imports = [
                top.self.modules.service.alertmanager
                config.system.services.mimir.idr.mimir.alertmanager.module
                config.system.services.grafana.idr.grafana.datasources.alerts.module
                extra
              ];
              idr.mesh.id = alertmanagerId;
            };
          };
        })
      ];
    # The configuration of a webhook, with its URL as a secret.
    notifying = {config, ...}: {
      idr.secrets.webhook = {
        exec = "printf %s ${marker}";
        secrets = {};
      };
      idr.alertmanager.settings = {
        route = {
          receiver = "ops";
          group_by = ["alertname" "source"];
        };
        receivers = [
          {
            name = "ops";
            webhook_configs = [
              {
                url_file = config.idr.secrets.webhook;
                send_resolved = null;
              }
            ];
          }
        ];
      };
    };
    single = alerting notifying;
    replicated = extra:
      alerting {
        imports = [notifying extra];
        idr.alertmanager.replicas = {
          enable = true;
          psk.exec = "printf test-psk";
        };
      };
    replicas = replicated {};
    replica = service replicas;
    replicaPsk = replica.idr.alertmanager.replicas.psk;
    service = config: config.system.services.alertmanager;
    unit = config: config.systemd.services.alertmanager;
    configuration = config: (service config).configData."alertmanager.json".source;
    text = config: builtins.unsafeDiscardStringContext (builtins.readFile (configuration config));
    webhook = (service single).idr.secrets.webhook;

    inventory = single.system.services.alloy.idr.telemetry.collector.inventory;
    pullProxy = let
      found = lib.filter (lib.hasPrefix "idr-telemetry-pull-alertmanager-9093-") (lib.attrNames single.systemd.services);
    in
      assert lib.length found == 1; single.systemd.services.${lib.head found};

    # Alone, without Grafana's data source.
    unreachable = machine [
      {
        system.services.alertmanager = {
          imports = [top.self.modules.service.alertmanager notifying];
          idr.mesh.id = alertmanagerId;
        };
      }
    ];
    # A receiver that no route can reach, which amtool refuses.
    broken = machine [
      {
        system.services.alertmanager = {
          imports = [top.self.modules.service.alertmanager];
          idr.mesh.id = alertmanagerId;
          idr.alertmanager.settings = {
            route.receiver = "nobody";
            receivers = [{name = "ops";}];
          };
        };
      }
    ];
    refused = pkgs.testers.testBuildFailure (configuration broken);
  in {
    checks.alertmanager-evaluation =
      # The configuration names the secret by the path of its file.
      assert builtins.fromJSON (text single)
      == {
        route = {
          receiver = "ops";
          group_by = ["alertname" "source"];
        };
        receivers = [
          {
            name = "ops";
            webhook_configs = [{url_file = webhook.path;}];
          }
        ];
      };
      assert !(lib.hasInfix marker (text single));
      assert (unit single).serviceConfig.SupplementaryGroups == [webhook.group];
      assert map (used: used.path) (service single).idr.secrets-used == [webhook.path];
      # Alertmanager reads the file again, so a changed secret reloads it.
      assert lib.all (config: (service config).idr.secrets-reloads == [webhook.reloadTarget] && (service config).idr.secrets-restarts == []) [single unreachable];
      # The stable path of the configuration, which a reload reads again.
      assert lib.hasSuffix "/bin/alertmanager" (lib.head (service single).process.argv);
      assert lib.tail (service single).process.argv
      == [
        "--config.file=/etc/system-services/alertmanager/alertmanager.json"
        "--storage.path=/var/lib/alertmanager-alertmanager"
        "--web.listen-address=[::]:9093"
        "--web.route-prefix=/"
        "--cluster.listen-address="
      ];
      # Further flags, but none that idr sets.
      assert failed (service (alerting {process.flags."--web.external-url" = "https://alerts.example.test/alertmanager/";})) == [];
      assert refuses (service (alerting {process.flags."--storage.path" = "/srv/alertmanager";})) "process.argv of service alertmanager gives --storage.path a second time: idr sets them, and Alertmanager does not start with a flag given twice.";
      assert toString single.environment.etc."system-services/alertmanager/alertmanager.json".source == toString (configuration single);
      assert lib.elem (toString (configuration single)) (map toString (unit single).reloadTriggers);
      assert let
        serviceConfig = (unit single).serviceConfig;
      in
        serviceConfig.Type
        == "exec"
        && serviceConfig.DynamicUser
        && serviceConfig.StateDirectory == "alertmanager-alertmanager"
        && serviceConfig.UMask == "0077"
        && lib.hasSuffix " Alertmanager http://127.0.0.1:9093/-/reload" serviceConfig.ExecReload
        && lib.hasSuffix " http://127.0.0.1:9093/-/ready" serviceConfig.ExecStartPost;
      assert (service single).idr.stateDirectories.default == "/var/lib/private/alertmanager-alertmanager";
      assert (service single).idr.mesh.healthChecks.ready.http
      == {
        host = "::1";
        port = 9093;
        path = "/-/ready";
        status = 200;
        tls = false;
      };
      # Its own metrics, on its port, where the collector reaches it through
      # a proxy in Alertmanager's namespace.
      assert lib.hasSuffix ":9093" inventory.sources.alertmanager.metrics.alertmanager.address;
      assert pullProxy.serviceConfig.IPAddressAllow == "127.0.0.1" && lib.hasInfix "/systemd-socket-proxyd " pullProxy.serviceConfig.ExecStart;
      assert pullProxy.serviceConfig.NetworkNamespacePath == "/run/idr-mesh-netns/alertmanager/namespace";
      # Only the modules of the ruler and of Grafana's data source make
      # Alertmanager reachable, by these two; the collector is no peer.
      assert lib.all (id:
        (service single).idr.mesh.peers.${id}.activeInbound
        == [
          {
            proto = "tcp";
            port = 9093;
          }
        ]) [mimirId grafanaId];
      assert lib.attrNames (service single).idr.mesh.peers == [mimirId grafanaId];
      assert (service unreachable).idr.mesh.peers == {};
      assert !(service single).idr.mesh.rolling.enable;
      assert failed (service single) == [] && failed (service unreachable) == [];
      assert !(builtins.tryEval (service (alerting {idr.alertmanager.port = 0;})).idr.alertmanager.port).success;
      assert failed replica == [];
      assert text replicas == text single;
      assert (unit replicas).serviceConfig.SupplementaryGroups == [webhook.group];
      assert lib.hasSuffix "-idr-alertmanager-replica" (lib.head replica.process.argv);
      assert lib.hasSuffix "/bin/ip" (lib.elemAt replica.process.argv 1);
      assert lib.elemAt replica.process.argv 2 == "9094";
      assert lib.hasSuffix "/bin/alertmanager" (lib.elemAt replica.process.argv 3);
      assert lib.drop 4 replica.process.argv
      == lib.init (lib.tail (service single).process.argv) ++ ["--cluster.peer=${alertmanagerId}.mesh:9094"];
      assert lib.attrNames replica.idr.mesh.peers == [mimirId grafanaId alertmanagerId];
      assert replica.idr.mesh.peers.${alertmanagerId}.psk == replicaPsk;
      assert replica.idr.mesh.peers.${alertmanagerId}.activeInbound
      == [
        {
          proto = "tcp";
          port = 9094;
        }
        {
          proto = "udp";
          port = 9094;
        }
      ];
      assert map (secret: secret.path) replica.idr.secrets-used == [webhook.path replicaPsk.path];
      assert replica.idr.secrets-restarts == [];
      assert lib.elem {
        service = "idr-mesh-apply@alertmanager";
        target = replicaPsk.restartTarget;
      }
      replicas.idr.secrets-restarts;
      assert replica.idr.mesh.rolling.enable;
      assert lib.elem "idr-mesh-drain@alertmanager.service" (unit replicas).wants;
      assert replica.idr.mesh.healthChecks == (service single).idr.mesh.healthChecks;
      assert lib.elem "AF_NETLINK" (unit replicas).serviceConfig.RestrictAddressFamilies;
      assert refuses (service (alerting {idr.alertmanager.replicas.enable = true;})) "needs a psk shared by all replicas.";
      assert refuses (service (replicated {idr.alertmanager.port = 9094;})) "cannot be 9094 with replicas enabled";
      assert refuses (service (replicated {idr.mesh.singleton.enable = true;})) "cannot run as a mesh singleton.";
      assert lib.all (flag:
        refuses (service (replicated {process.flags."${flag}" = "[::1]:9094";})) "gives ${flag} a second time")
      ["--cluster.listen-address" "--cluster.advertise-address"];
      # A secret in a header, which Alertmanager reads from the files listed.
      assert failed (service (alerting ({config, ...}: {
        idr.secrets.webhook.exec = "printf key";
        idr.alertmanager.settings.receivers = [
          {
            name = "ops";
            webhook_configs = [
              {
                url = "https://hooks.example.test/";
                http_config.http_headers.X-Api-Key.files = [config.idr.secrets.webhook];
              }
            ];
          }
        ];
      })))
      == [];
      # Refused: a secret outside a field that takes a file, and a port that
      # the ruler and Grafana do not connect to.
      assert refuses (service (alerting ({config, ...}: {
        idr.secrets.webhook.exec = "printf url";
        idr.alertmanager.settings = {
          receivers = [{webhook_configs = [{url = config.idr.secrets.webhook;}];}];
          templates = [config.idr.secrets.webhook];
          global.slack_api_url_file = config.idr.secrets.webhook;
        };
      }))) "idr.alertmanager.settings of service alertmanager has secrets at receivers[0].webhook_configs[0].url, templates[0]: Alertmanager takes a secret only as a file, in a field whose name ends in `_file`, such as `url_file` in place of `url`, or in `http_headers.<name>.files` in place of `secrets`.";
      assert let
        moved = service (alerting {idr.alertmanager.port = 9094;});
      in
        refuses moved "sends alerts to port 9093, but idr.alertmanager.port of the service ${alertmanagerId} that imports its module is 9094."
        && refuses moved "connects to port 9093, but idr.alertmanager.port of the service ${alertmanagerId} that imports its module is 9094.";
        pkgs.runCommand "alertmanager-evaluation" {} ''
          # amtool accepted the configuration that the machine runs, and
          # refused the broken one.
          test -s ${configuration single}
          test -x ${lib.head replica.process.argv}
          grep -q 'undefined receiver "nobody" used in route' ${refused}/testBuildFailure.log
          touch "$out"
        '';
  };
}
