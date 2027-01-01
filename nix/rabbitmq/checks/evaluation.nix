# How idr.rabbitmq becomes RabbitMQ's files, units and mesh settings, with
# the README's configurations on a cluster of three machines, and which
# mistakes evaluation refuses. Evaluated only, but for the result: the
# derivation in which promtool tests the alerts.
{
  top,
  lib,
  system,
}: let
  brokerId = "4b1c0d2e9f10";
  ordersId = "7d3e5a1b2c40";
  archiveId = "a4c2e6f8b1d3";
  prefix = "fdb4:cb46:0ef1";
  secret = key: {
    sopsFile = ./fixtures/secrets.enc.json;
    inherit key;
  };
  examples = import ./examples.nix {inherit secret ordersId;};

  machine = machineWith [];
  machineWith = extra: hostName: services:
    (top.inputs.nixpkgs.lib.nixosSystem {
      inherit system;
      specialArgs = {inherit (top) inputs;};
      modules = [
        {
          imports = builtins.attrValues {inherit (top.self.modules.nixos) mesh sops secrets systemd;} ++ extra;
          networking.hostName = hostName;
          idr.mesh.etcd.main = {
            ipv6Prefix = prefix;
            endpoint = "http://localhost:2379";
          };
          system.services = services;
        }
      ];
    })
    .config;
  broker = changes: {
    imports = [
      top.self.modules.service.rabbitmq
      examples.broker
      (examples.cluster brokerId)
      (examples.declarations archiveId)
      (examples.tls brokerId)
      changes
    ];
    idr.mesh.id = brokerId;
    idr.dataDirs.default.path = "/p1/rabbitmq";
  };
  # rabbitmq-1 runs a member and the orders application.
  first = changes:
    machine "rabbitmq-1" {
      rabbitmq = broker changes;
      orders = {config, ...}: {
        imports = [
          top.self.modules.service.mesh
          examples.application
          (machine "rabbitmq-2" {rabbitmq = broker changes;}).system.services.rabbitmq.idr.rabbitmq.clients.orders.module
        ];
        idr.mesh.id = ordersId;
        process.argv = ["/bin/orders"];
      };
    };
  one = first {};
  service = one.system.services.rabbitmq;
  orders = one.system.services.orders;
  environment = one.systemd.services.rabbitmq.environment;
  conf = environment.RABBITMQ_CONFIG_FILE.text;
  cli = builtins.fromJSON (builtins.unsafeDiscardStringContext service.configData."rabbitmq-cli.json".text);
  declared = service.idr.rabbitmq.definitions;
  failed = config: map (assertion: assertion.message) (lib.filter (assertion: !assertion.assertion) config.assertions);
  refuses = changes: text: lib.any (lib.hasInfix text) (failed (first changes).system.services.rabbitmq);
  # A broker of one member, without the cluster's settings.
  single = changes:
    machine "rabbitmq-1" {
      rabbitmq = {
        imports = [top.self.modules.service.rabbitmq examples.broker changes];
        idr.mesh.id = brokerId;
      };
    };
  second = machine "rabbitmq-2" {rabbitmq = broker {};};
  unitText = config: name: config.systemd.units."${name}.service".text;

  # Brokers on a machine with a collector: one with the plugin's defaults and
  # the tests of its alerts, one with overrides, one whose TLS listener the
  # operator declares, one whose metrics come from a file, and one without
  # metrics.
  monitored =
    machineWith [(lib.modules.importApply ../../telemetry/checks/collector.nix {inherit top;})] "rabbitmq-1"
    (lib.mapAttrs (_: {
        id,
        changes,
      }: {
        imports = [top.self.modules.service.rabbitmq examples.broker changes];
        idr.mesh.id = id;
      }) {
        rabbitmq = {
          id = "111111111111";
          changes = {
            imports = [(import ./alert-tests.nix).module];
            idr.rabbitmq.plugins = ["rabbitmq_prometheus"];
          };
        };
        adjusted = {
          id = "222222222222";
          changes.idr = {
            rabbitmq = {
              plugins = ["rabbitmq_prometheus"];
              settings."prometheus.tcp.listener" = "127.0.0.1:15693";
            };
            telemetry.alerts.idr-rabbitmq.rules = {
              IdrRabbitmqMemoryHigh.for = "30m";
              IdrRabbitmqDiskSpaceLow.enable = false;
            };
          };
        };
        encrypted = {
          id = "333333333333";
          changes.idr = {
            rabbitmq = {
              plugins = ["rabbitmq_prometheus"];
              settings = {
                "prometheus.tcp.listener" = "none";
                "prometheus.ssl.port" = 15691;
              };
            };
            telemetry.metrics.rabbitmq = {
              format = "prometheus";
              tcp = {
                port = 15691;
                tls.serverName = "mq.example.test";
              };
            };
          };
        };
        unmeasured = {
          id = "444444444444";
          changes = {};
        };
        filed = {
          id = "555555555555";
          changes.idr.telemetry.metrics.rabbitmq = {
            format = "prometheus";
            file = "/run/filed/metrics.prom";
          };
        };
      });
  monitoredSources = monitored.system.services.telemetry-collector.idr.telemetry.collector.inventory.sources;
  alertRules = source: lib.listToAttrs (map (rule: lib.nameValuePair rule.alert rule) monitoredSources.${source}.alerts.idr-rabbitmq.group.rules);
  promql = import ../../telemetry/checks/promql.nix {inherit lib;};
in
  assert failed service == [];
  assert failed orders == [];
  # The module's defaults, the declared settings, and secrets as files.
  assert lib.hasInfix "definitions.import_backend = local_filesystem\n" conf;
  assert lib.hasInfix "quorum_queue.continuous_membership_reconciliation.target_group_size = 3\n" conf;
  assert lib.hasInfix "stream.replication.address_family = inet6\n" conf;
  assert lib.hasInfix "default_queue_type = quorum\n" conf;
  assert lib.hasInfix "listeners.ssl.default = 5671\n" conf;
  assert !(lib.hasInfix "stream.advertised_host" conf);
  assert let
    text = (single {idr.rabbitmq.settings = {"quorum_queue.continuous_membership_reconciliation.enabled" = null;};}).systemd.services.rabbitmq.environment.RABBITMQ_CONFIG_FILE.text;
  in
    !(lib.hasInfix "continuous_membership_reconciliation.enabled" text) && lib.hasInfix "continuous_membership_reconciliation.target_group_size" text;
  assert let
    secrets = single {
      idr.rabbitmq.settings = {
        cluster_name = secret "cluster-name";
        "ssl_options.cacertfile" = secret "ca";
      };
    };
    text = secrets.systemd.services.rabbitmq.environment.RABBITMQ_CONFIG_FILE.text;
  in
    lib.hasInfix "cluster_name = $(</run/credentials/rabbitmq.service/setting-cluster_name)\n" text
    && lib.hasInfix "ssl_options.cacertfile = /run/credentials/rabbitmq.service/setting-ssl_options.cacertfile\n" text
    && lib.length secrets.systemd.services.rabbitmq.serviceConfig.LoadCredential == 2
    && lib.length secrets.system.services.rabbitmq.idr.secrets-restarts == 2;
  assert lib.hasInfix "stream.advertised_host = $(</run/rabbitmq/stream-host)\n" (single {idr.rabbitmq.plugins = ["rabbitmq_stream"];}).systemd.services.rabbitmq.environment.RABBITMQ_CONFIG_FILE.text;
  assert service.idr.mesh.instanceName.generate && service.idr.mesh.initialInstance == "rabbitmq-bootstrap";
  assert lib.hasInfix "/run/idr-mesh/peers/${brokerId}.hosts" environment.ERL_INETRC.text;
  assert lib.hasInfix "cluster_formation.k8s.seed_node = $(</run/rabbitmq/seed)" conf;
  assert !(cli.environment ? RABBITMQ_NODENAME);
  assert (single {}).system.services.rabbitmq.idr.mesh.initialInstance == service.idr.mesh.initialInstance;
  # The members reach each other; the client reaches AMQP and AMQPS.
  assert lib.mapAttrs (_: entry: entry.port) service.idr.mesh.peers.${brokerId}.inbound
  == {
    epmd = 4369;
    distribution = 25672;
    replication = {
      from = 6000;
      to = 6500;
    };
    cli = {
      from = 35672;
      to = 35682;
    };
  };
  assert map (entry: entry.port) service.idr.mesh.peers.${ordersId}.activeInbound == [5671 5672];
  assert map (entry: entry.port) (single {idr.rabbitmq.plugins = ["rabbitmq_stream"];}).system.services.rabbitmq.idr.mesh.peers.${ordersId}.activeInbound == [5552 5672];
  assert !((single {}).system.services.rabbitmq.idr.mesh.peers ? ${brokerId});
  assert service.idr.mesh.healthChecks.amqp.tcp.port == 5672;
  # A cluster's member without AMQP still has a check that gates its traffic.
  assert let
    quiet = machine "rabbitmq-2" {
      rabbitmq = broker {
        idr.rabbitmq.settings = {
          "listeners.tcp" = "none";
          "listeners.ssl.default" = lib.mkForce null;
        };
      };
    };
  in
    lib.mapAttrs (_: check: check.required) quiet.system.services.rabbitmq.idr.mesh.healthChecks == {broker = true;};
  # One broker role, independent of the machine's host name.
  assert unitText second "rabbitmq" == unitText one "rabbitmq";
  assert unitText second "rabbitmq-definitions" == unitText one "rabbitmq-definitions";
  assert let
    metrics = settings:
      (single {
        idr.rabbitmq = {
          plugins = ["rabbitmq_prometheus"];
          inherit settings;
        };
      }).system.services.rabbitmq.idr.telemetry.metrics;
    custom =
      (metrics {
        "prometheus.tcp.ip" = "::";
        "prometheus.tcp.port" = "15693";
        "prometheus.path" = "/stats";
      }).rabbitmq.tcp;
  in
    service.idr.telemetry.metrics
    == {}
    && (metrics {}).rabbitmq.tcp.port == 15692
    && custom.address == "::1"
    && custom.port == 15693
    && custom.path == "/stats"
    && metrics {"prometheus.tcp.listener" = "none";} == {}
    && metrics {"prometheus.authentication.enabled" = true;} == {};
  # The alerts on RabbitMQ's own metrics, only where a collector scrapes them.
  assert !((single {idr.rabbitmq.plugins = ["rabbitmq_prometheus"];}).system.services.rabbitmq.idr.telemetry.alerts ? idr-rabbitmq);
  assert lib.mapAttrs (_: source: source.alerts ? idr-rabbitmq) {inherit (monitoredSources) rabbitmq adjusted encrypted unmeasured filed;}
  == {
    rabbitmq = true;
    adjusted = true;
    encrypted = true;
    unmeasured = false;
    filed = false;
  };
  assert lib.all (name: failed monitored.system.services.${name} == []) ["rabbitmq" "adjusted" "encrypted" "unmeasured" "filed"];
  # The name that the rules select as the endpoint.
  assert lib.all (source: lib.attrNames monitoredSources.${source}.metrics == ["rabbitmq"]) ["rabbitmq" "adjusted" "encrypted"];
  assert lib.hasSuffix ":15693" monitoredSources.adjusted.metrics.rabbitmq.address && monitoredSources.adjusted.metrics.rabbitmq.path == "/metrics";
  assert promql.tested "rabbitmq" monitored.system.services.rabbitmq {inherit (monitoredSources.rabbitmq.alerts) idr-rabbitmq;};
  # An operator's definitions replace the defaults.
  assert (alertRules "adjusted").IdrRabbitmqMemoryHigh.for == "1800s";
  assert lib.attrNames (alertRules "adjusted") == lib.remove "IdrRabbitmqDiskSpaceLow" (lib.attrNames (alertRules "rabbitmq"));
  # The definitions: typed vhosts and clients merged into upstream's lists,
  # entries of the same identity merged. A client's permissions declare their
  # vhost.
  assert declared.vhosts == [{name = "orders";}];
  assert map (user: removeAttrs user ["password"]) declared.users
  == [
    {
      name = "orders";
      tags = [];
    }
  ];
  assert (lib.head declared.users).password.source.key == "orders-password";
  assert declared.permissions
  == [
    {
      user = "orders";
      vhost = "orders";
      configure = "^orders\\.";
      write = ".*";
      read = "^orders\\.";
    }
  ];
  assert map (input: input.source.key) (lib.attrValues service.idr.secrets.definitions.source.secrets) == ["archive-uri" "orders-password"] || map (input: input.source.key) (lib.attrValues service.idr.secrets.definitions.source.secrets) == ["orders-password" "archive-uri"];
  assert let
    merged =
      (single {
        idr.rabbitmq.vhosts.orders.description = "Orders";
        idr.rabbitmq.definitions = {
          queues = [
            {
              vhost = "orders";
              name = "orders.jobs";
              arguments."x-delivery-limit" = 5;
            }
          ];
          users = [
            {
              name = "audit";
              password = secret "audit-password";
            }
          ];
        };
      })
      .system
      .services
      .rabbitmq
      .idr
      .rabbitmq
      .definitions;
  in
    merged.queues
    == [
      {
        vhost = "orders";
        name = "orders.jobs";
        durable = true;
        arguments = {
          "x-queue-type" = "quorum";
          "x-delivery-limit" = 5;
        };
      }
    ]
    && merged.vhosts
    == [
      {
        name = "orders";
        description = "Orders";
      }
    ]
    && map (user: user.password.source.key) merged.users == ["orders-password" "audit-password"];
  assert environment.RABBITMQ_PLUGINS_DIR == "${service.idr.rabbitmq.package}/plugins";
  assert lib.hasSuffix ":/srv/plugins" (single {idr.rabbitmq.pluginDirs = ["/srv/plugins"];}).systemd.services.rabbitmq.environment.RABBITMQ_PLUGINS_DIR;
  # The application connects with what the client module gives it.
  assert orders.idr.rabbitmq-client.orders.host == "${brokerId}.mesh";
  assert orders.idr.rabbitmq-client.orders.port == 5672;
  assert orders.idr.rabbitmq-client.orders.tlsPort == 5671;
  assert orders.idr.rabbitmq-client.orders.user == "orders";
  assert orders.idr.secrets.rabbitmq-orders.source.key == "orders-password";
  assert orders.idr.mesh.peers.${brokerId}.psk.source.key == "orders-psk";
  assert orders.idr.mesh.peers.${brokerId}.trust == ["ca"];
  assert let
    binding = {
      vhost = "orders";
      source = "events";
      destination = "jobs";
      destination_type = "queue";
      routing_key = "";
    };
    bindings =
      (single {
        idr.rabbitmq.definitions.bindings = [
          (binding // {arguments.region = "east";})
          (binding // {arguments.region = "west";})
          (binding // {_id = "combined";})
          {
            _id = "combined";
            arguments.kind = "job";
          }
        ];
      }).system.services.rabbitmq.idr.rabbitmq.definitions.bindings;
  in
    bindings == map (arguments: binding // {inherit arguments;}) [{region = "east";} {region = "west";} {kind = "job";}];
  assert let
    gatewayId = "9e9e9e9e9e9e";
    management =
      (single {
        idr.rabbitmq = {
          plugins = ["rabbitmq_management"];
          settings."listeners.tcp" = "none";
          gateways.public.management = ["mq.example.test"];
        };
        idr.envoy.gateways.public = {
          id = gatewayId;
          psk = secret "members-psk";
          ingress.certificates.tls-mq = ./fixtures/mq.enc.json;
        };
      }).system.services.rabbitmq;
    ingress = management.idr.envoy.gateways.public.ingress;
    envoy =
      (machine "gateway" {
        gateway = {
          imports = [management.idr.envoy.gateways.public.module];
          idr.mesh.id = gatewayId;
        };
      }).system.services.gateway.idr.envoy;
  in
    failed management
    == []
    && ingress.tlsListeners == ["https" "http3"]
    && lib.all (listener: listener.name != "amqps") envoy.resources.listeners
    && lib.attrNames envoy.meshClusters == ["${brokerId}-management"]
    && map (entry: entry.port) management.idr.mesh.peers.${gatewayId}.activeInbound == [15672];
  assert let
    rotated = first {
      idr.rabbitmq.clients.orders = {
        activeUser = "orders-next";
        otherPasswords.orders-next = secret "orders-password-2";
      };
    };
    application = rotated.system.services.orders;
    objects = rotated.system.services.rabbitmq.idr.rabbitmq.definitions;
  in
    application.idr.rabbitmq-client.orders.user
    == "orders-next"
    && application.idr.secrets.rabbitmq-orders.source.key == "orders-password-2"
    && map (permission: permission.user) objects.permissions == ["orders" "orders-next"];
  # Mistakes that evaluation refuses.
  assert refuses {idr.rabbitmq.clients.orders.activeUser = "missing";} "activeUser";
  assert refuses {idr.rabbitmq.clients.orders.otherPasswords.orders = secret "orders-password";} "distinct login";
  assert refuses {
    idr.rabbitmq.definitions.global_parameters = [
      {
        name = "idr-declared";
        value = 1;
      }
    ];
  } "reserved";
  assert refuses {idr.mesh.peers.${brokerId}.psk = lib.mkForce null;} "reach each other";
  # The client module refuses another service, and a password that the
  # client's machine cannot provide.
  assert let
    client = changes: id:
      failed
      (machine "rabbitmq-1" {
        orders = {
          imports = [top.self.modules.service.mesh (single changes).system.services.rabbitmq.idr.rabbitmq.clients.orders.module];
          idr.mesh.id = id;
          process.argv = ["/bin/orders"];
        };
      })
      .system
      .services
      .orders;
  in
    lib.any (lib.hasInfix "is for the service with the mesh ID ${ordersId}") (client {} "aaaaaaaaaaaa")
    && lib.any (lib.hasInfix "carry their sources") (client {
        idr.rabbitmq.clients.orders.password = lib.mkForce {
          path = "/run/orders-password";
          group = "root";
          reloadTarget = "orders-password.target";
          restartTarget = "orders-password.target";
        };
      }
      ordersId);
    promql.verification monitored
