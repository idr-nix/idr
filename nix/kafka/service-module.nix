top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkDefault mkOption types;
  cfg = config.idr.kafka;
  mesh = config.idr.mesh;
  meshId =
    if mesh.enable
    then mesh.id
    else null;
  applyAccess = mesh.enable || cfg.topics != {};
  pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
  unit = config.systemd.unitName or (baseNameOf (dirOf config.configData."server.properties".path));
  instance =
    if builtins.match "[A-Za-z0-9_-]{1,25}" unit != null
    then "kafka-${unit}"
    else "kafka-${builtins.substring 0 16 (builtins.hashString "sha256" unit)}";
  state = "/var/lib/${instance}";
  runtime = "/run/${instance}";
  configFile = "${runtime}/server.properties";
  credentialDirectory = "/run/credentials/${unit}.service";

  automatic = cfg.replicas.enable && cfg.replicas.controllers != null;
  rebalance = automatic && cfg.replicas.rebalance;
  nodeIdType = types.ints.between 0 2147483647;
  nodeId =
    if cfg.replicas.enable && cfg.replicas.node != null
    then cfg.replicas.nodes.${cfg.replicas.node} or 0
    else 0;
  ids = lib.attrValues cfg.replicas.nodes;
  initialize = automatic || !cfg.replicas.enable || (cfg.replicas.bootstrapNode != null && cfg.replicas.node == cfg.replicas.bootstrapNode);
  version = builtins.match "([0-9]+\\.[0-9]+-)?(4\\.[0-9]+\\.[0-9]+)([-+].*)?" (lib.getVersion cfg.package);

  scalar = types.oneOf [types.str types.int types.bool types.float top.idr-lib.types.settingsSecret];
  settings = lib.filterAttrs (_: v: v != null) cfg.settings;
  kafkaTypes = import ./types.nix {inherit lib;};
  plugin = pkgs.callPackage ./plugin {kafka = cfg.package;};
  jar = "${plugin}/share/java/idr-kafka.jar";
  java = lib.getExe' (cfg.package.jre or pkgs.jdk17_headless) "java";
  owned =
    {
      "controller.listener.names" = "CONTROLLER";
      "inter.broker.listener.name" = "PLAINTEXT";
      "listener.security.protocol.map" = "PLAINTEXT:PLAINTEXT,CONTROLLER:PLAINTEXT";
    }
    // lib.optionalAttrs mesh.enable {
      "principal.builder.class" = "idr.kafka.MeshPrincipalBuilder";
      "idr.mesh.prefix" = toString mesh.ipv6Prefix;
    };
  authorization = settings ? "authorizer.class.name";
  ownPrincipal = "User:${mesh.id}";
  superUsers = lib.toList (settings."super.users" or []);
  ownedKeys =
    lib.attrNames owned
    ++ [
      "process.roles"
      "node.id"
      "listeners"
      "advertised.listeners"
      "security.inter.broker.protocol"
      "controller.quorum.voters"
      "controller.quorum.bootstrap.servers"
      "controller.quorum.auto.join.enable"
      "log.dirs"
      "log.dir"
      "metadata.log.dir"
    ];
  ownedSet = lib.filter (key: settings ? ${key}) ownedKeys;

  secrets = lib.unique (lib.concatMap (value: lib.filter top.idr-lib.isSecret (lib.toList value)) (lib.attrValues settings));
  credentialName = secret: "kafka-${builtins.substring 0 16 (builtins.hashString "sha256" (toString secret.path))}";
  property = value:
    if top.idr-lib.isSecret value
    then "\${idr-credentials:${credentialDirectory}:${credentialName value}}"
    else if lib.isBool value
    then lib.boolToString value
    else if lib.isList value
    then lib.concatMapStringsSep "," property value
    else toString value;
  providers = lib.filter (name: name != "") (map lib.strings.trim (lib.splitString "," (property (settings."config.providers" or ""))));
  secretProvider = lib.optionalAttrs (secrets != []) {
    "config.providers" = providers ++ ["idr-credentials"];
    "config.providers.idr-credentials.class" = "org.apache.kafka.common.config.provider.DirectoryConfigProvider";
    "config.providers.idr-credentials.param.allowed.paths" = credentialDirectory;
  };
  # Kafka separates super users with semicolons.
  template = (pkgs.formats.javaProperties {}).generate "${instance}.properties" (lib.mapAttrs (key: value:
    if key == "super.users"
    then lib.concatMapStringsSep ";" property (lib.toList value)
    else property value) (
    settings
    // owned
    // lib.optionalAttrs (!automatic) {
      "process.roles" = "broker,controller";
      "node.id" = nodeId;
    }
    // lib.optionalAttrs (cfg.replicas.enable && !automatic) {"controller.quorum.auto.join.enable" = true;}
    // secretProvider
  ));

  genesis = "kafka-genesis";
  meshState = mesh.sharedDirectory;
  bootstrap =
    if mesh.enable && cfg.replicas.enable && initialize
    then {
      claim = "/run/idr-mesh/shared/${mesh.id}/${genesis}.json";
      proposal = "${meshState}/proposals/${genesis}.json";
      stored = "${meshState}/values/${mesh.id}/${genesis}.json";
      identity = "${meshState}/host/instance.json";
      install = lib.getExe' pkgs.coreutils "install";
      sync = lib.getExe' pkgs.coreutils "sync";
    }
    else null;
  ip = lib.getExe' pkgs.iproute2 "ip";
  broker = toString (pkgs.writers.writeNu "idr-kafka" (builtins.readFile ../mesh/own-address.nu + builtins.readFile ./broker.nu));
  kcat = lib.getExe (pkgs.kcat.override {
    avro-c = null;
    libserdes = null;
  });
  parameters = pkgs.writeText "${instance}.json" (builtins.toJSON {
    inherit bootstrap configFile initialize ip nodeId state rebalance meshId;
    controllers =
      if automatic
      then cfg.replicas.controllers
      else null;
    controllerHost =
      if mesh.enable && cfg.replicas.enable && !automatic && lib.isString mesh.instanceName
      then "${mesh.instanceName}.${mesh.id}.mesh"
      else null;
    inherit (cfg) clusterId port controllerPort metricsPort;
    controllerDns =
      if mesh.enable && cfg.replicas.enable
      then "${mesh.id}.mesh:${toString cfg.controllerPort}"
      else null;
    storage = lib.getExe' cfg.package "kafka-storage.sh";
    notify = lib.getExe' systemdPackage "systemd-notify";
  });
  # The formatter parses and checks Kafka's configuration without starting
  # a broker. A provider may need credentials or other runtime inputs.
  verified =
    if secrets == [] && providers == [] && pkgs.stdenv.buildPlatform.canExecute pkgs.stdenv.hostPlatform
    then
      pkgs.runCommand "${instance}-verified.properties" {} ''
        CLASSPATH=${jar} ${broker} verify ${parameters} ${template} "$TMPDIR"
        cp ${template} "$out"
      ''
    else template;

  # On the mesh only the holder of the kafka-access lease applies the declaration.
  brokers =
    if cfg.replicas.enable
    then lib.length ids
    else 1;
  defaultFactor = lib.toInt (toString (settings."default.replication.factor" or 1));
  factorOf = topic: lib.defaultTo defaultFactor topic.replicationFactor;
  # A topic without an override inherits the broker's minimum.
  minIsrOf = topic: let
    value = lib.defaultTo (settings."min.insync.replicas" or 1) (topic.config."min.insync.replicas" or null);
  in
    if lib.isInt value
    then value
    else if lib.isString value && builtins.match "[0-9]+" value != null
    then lib.toIntBase10 value
    else null;
  topicNames = lib.attrNames cfg.topics;
  invalidTopics = lib.filter (name: builtins.match "[A-Za-z0-9._-]{1,249}" name == null || lib.elem name ["." ".." "__consumer_offsets" "__transaction_state" "__share_group_state" "__cluster_metadata"]) topicNames;
  widerTopics = lib.optionals (!automatic) (lib.attrNames (lib.filterAttrs (_: topic: factorOf topic > brokers) cfg.topics));
  unsafeTopics = lib.attrNames (lib.filterAttrs (_: topic: minIsrOf topic != null && minIsrOf topic > factorOf topic) cfg.topics);
  principals = ["User:*" ownPrincipal] ++ map (id: "User:${id}") (lib.attrNames cfg.clients);
  strangers = lib.attrNames (lib.filterAttrs (_: acl: !lib.elem acl.principal principals) cfg.acls);
  declaration = pkgs.writeText "${instance}-access.json" (builtins.toJSON {
    version = 1;
    authorization = mesh.enable && authorization;
    inherit rebalance;
    topics =
      lib.mapAttrs (_: topic: {
        inherit (topic) partitions;
        replicationFactor = factorOf topic;
        config = lib.mapAttrs (_: property) (lib.filterAttrs (_: value: value != null) topic.config);
      })
      cfg.topics;
    acls = lib.concatLists (lib.mapAttrsToList (_: acl:
      map (operation: {
        inherit (acl) principal host permission;
        inherit operation;
        resourceType = acl.resource.type;
        resourceName = acl.resource.name;
        inherit (acl.resource) patternType;
      })
      acl.operations)
    cfg.acls);
  });
  # Kafka's own rules for the topic configuration, while the machine is built.
  checkedDeclaration =
    if pkgs.stdenv.buildPlatform.canExecute pkgs.stdenv.hostPlatform
    then
      pkgs.runCommand "${instance}-access.json" {} ''
        ${java} -cp '${jar}:${cfg.package}/libs/*' idr.kafka.Access verify ${declaration}
        cp ${declaration} "$out"
      ''
    else declaration;
  accessMetrics = "/run/${instance}-access/access.prom";
  accessParameters = pkgs.writeText "${instance}-access-parameters.json" (builtins.toJSON {
    declaration = checkedDeclaration;
    registry =
      if mesh.enable && rebalance
      then bootstrap.claim
      else null;
    inherit (cfg) clusterId;
    check = lib.optionals mesh.enable mesh.declarations.kafka-access.check;
    lease =
      if mesh.enable
      then "/run/idr-mesh/leases/kafka-access.json"
      else null;
    metrics = accessMetrics;
    inherit (cfg) port;
  });
  accessLogging = pkgs.writeText "${instance}-access-log4j2.json" (builtins.toJSON {
    Configuration = {
      Appenders.Console = {
        name = "journal";
        PatternLayout.pattern = "%p %m (%c)%n";
      };
      Loggers.Root = {
        level = "warn";
        AppenderRef.ref = "journal";
      };
    };
  });
  # Only the lease holder applies the declaration. Replicas on one machine
  # have different telemetry source names.
  own = "kafka_cluster=${builtins.toJSON cfg.clusterId}";
  jmx = ''${own},endpoint="kafka"'';
  alerts =
    {
      IdrKafkaDeclarationNotApplied = {
        expr = "time() - max by (kafka_cluster) (idr_kafka_access_applied_time_seconds{${own}}) > 900";
        for = "5m";
        annotations.summary = "No broker of Kafka {{ $labels.kafka_cluster }} has applied the declared topics and ACLs for 15 minutes: steps fail, or the broker that holds the lease has another declaration than the newest.";
      };
      IdrKafkaTopicRefused = {
        expr = "max by (kafka_cluster, topic) (idr_kafka_access_topic_refused{${own}}) > 0";
        for = "5m";
        annotations.summary = "Kafka {{ $labels.kafka_cluster }} keeps the topic {{ $labels.topic }} as it is: it has more partitions than declared, or another replication factor.";
      };
    }
    // lib.optionalAttrs cfg.replicas.enable {
      IdrKafkaUnderReplicated = {
        expr = ''max by (kafka_cluster) (kafka_server_replicamanager_value{${jmx},name="UnderReplicatedPartitions"}) > 0'';
        for = "5m";
        annotations.summary = "Kafka ${cfg.clusterId} has under-replicated partitions.";
      };
      IdrKafkaPartitionsOffline = {
        expr = ''max by (kafka_cluster) (kafka_controller_kafkacontroller_value{${jmx},name="OfflinePartitionsCount"}) > 0'';
        for = "2m";
        labels.severity = "page";
        annotations.summary = "Kafka ${cfg.clusterId} has offline partitions. Check the partition leaders and broker health.";
      };
      IdrKafkaLeaderMissing = {
        expr = ''(sum(kafka_server_raft_state{${jmx},state="leader"}) or vector(0)) != 1'';
        for = "3m";
        labels = {
          kafka_cluster = cfg.clusterId;
          severity = "page";
        };
        annotations.summary = "Kafka ${cfg.clusterId} reports {{ $value }} KRaft leaders.";
      };
    };

  exporter = pkgs.prometheus-jmx-javaagent;
  metricsConfig = pkgs.writeText "${instance}-jmx.json" (builtins.toJSON {
    lowercaseOutputName = true;
    includeObjectNames = [
      "kafka.server:type=BrokerTopicMetrics,name=*"
      "kafka.server:type=ReplicaManager,name=*"
      "kafka.server:type=raft-metrics"
      "kafka.controller:type=KafkaController,name=*"
    ];
    rules = [
      {
        pattern = "kafka.server<type=raft-metrics><>current-state: (.+)";
        name = "kafka_server_raft_state";
        labels.state = "$1";
        value = 1;
        type = "GAUGE";
      }
      {pattern = ".*";}
    ];
  });
  logging = pkgs.writeText "${instance}-log4j2.json" (builtins.toJSON {
    Configuration = {
      Appenders.Console = {
        name = "journal";
        PatternLayout.pattern = "%p %m (%c)%n";
      };
      Loggers = {
        Root = {
          level = "info";
          AppenderRef.ref = "journal";
        };
        # Kafka's config dump prints resolved values of ordinary string settings.
        Logger = {
          name = "org.apache.kafka.common.config.AbstractConfig";
          level = "warn";
        };
      };
    };
  });
  agent = "${exporter}/lib/jmx_prometheus_javaagent-${exporter.version}.jar=127.0.0.1:${toString cfg.metricsPort}:${metricsConfig}";
  tcp = port: {
    proto = "tcp";
    inherit port;
  };
in {
  _class = "service";
  key = toString ./service-module.nix;
  imports = [
    top.self.modules.service.preset
    (lib.modules.importApply ../mesh/service-module.nix top)
    top.self.modules.service.telemetry
    ({options, ...}: {config = lib.optionalAttrs (options ? idr.stateDirectories) {idr.stateDirectories.default = "/var/lib/private/${instance}";};})
  ];

  options.idr.kafka = {
    package = mkOption {
      type = types.package;
      default = pkgs.apacheKafka;
      defaultText = lib.literalExpression "pkgs.apacheKafka";
      description = "Apache Kafka 4.x package to run. Replicas use controller auto-join from Kafka 4.2 or later.";
    };
    clusterId = mkOption {
      type = types.strMatching "[A-Za-z0-9_-]{21}[AQgw]";
      description = "Kafka's cluster ID from `kafka-storage.sh random-uuid`. Use one ID across the replicas and keep it with their data.";
    };
    port = mkOption {
      type = types.ints.between 1 65535;
      default = 9092;
      description = "TCP port for Kafka clients and broker replication.";
    };
    controllerPort = mkOption {
      type = types.ints.between 1 65535;
      default = 9093;
      description = "TCP port for the KRaft controllers, reachable by replicas of this mesh service.";
    };
    metricsPort = mkOption {
      type = types.ints.between 1 65535;
      default = 9404;
      description = "TCP port for the Prometheus JMX exporter's HTTP endpoint on the workload's loopback.";
    };
    bootstrapServers = mkOption {
      type = types.str;
      readOnly = true;
      default = "${
        if mesh.enable
        then "${mesh.id}.mesh"
        else "[::1]"
      }:${toString cfg.port}";
      defaultText = lib.literalMD "The broker port at the service's mesh name or on IPv6 loopback outside the mesh.";
      description = "Bootstrap address for this Kafka service's clients.";
    };
    settings = mkOption {
      type = types.submodule {freeformType = types.attrsOf (types.nullOr (types.either scalar (types.listOf scalar)));};
      default = {};
      description = ''
        Kafka's server.properties, with dotted keys written as quoted strings.
        Lists become comma-separated values and null values are omitted. A
        Kafka setting can read a secret reference or a SOPS secret source
        through Kafka's directory config provider. Changing a settings secret
        restarts the broker. IDR sets the listeners, KRaft identity and storage
        paths. On the mesh IDR also sets the principal builder. `super.users`, a list, adds
        principals to the brokers' own.
      '';
    };
    topics = mkOption {
      type = types.attrsOf kafkaTypes.topic;
      default = {};
      example = lib.literalExpression ''{orders = {partitions = 3; config."retention.ms" = 604800000;};}'';
      description = "Topics that the brokers create and keep as declared, by name. A topic that is no longer declared stays as it is.";
    };
    acls = mkOption {
      type = types.attrsOf (kafkaTypes.acl []);
      default = {};
      description = "ACL bindings of the cluster, by labels of your choice: the brokers keep these and remove any others. A client's module adds its own.";
    };
    replicas = {
      enable = lib.mkEnableOption "a KRaft quorum of combined brokers and controllers on the mesh";
      psk = mkOption {
        type = top.idr-lib.types.secret;
        description = "WireGuard preshared key for the brokers to peer with their own mesh service.";
      };
      controllers = mkOption {
        type = types.nullOr (types.ints.between 3 2147483647);
        default = null;
        example = 3;
        description = ''
          Number of initial brokers that also serve as KRaft controllers.
          Set this instead of assigning node IDs by hand. The first members
          to register fill these positions, and later members run as brokers
          alone. Keep this count fixed for the lifetime of the cluster.
        '';
      };
      rebalance = mkOption {
        type = types.bool;
        default = true;
        description = "With automatic IDs, move partition replicas of declared topics to new brokers after expansion. Leave false to manage reassignment by hand.";
      };
      nodes = mkOption {
        type = types.attrsOf nodeIdType;
        default = {};
        description = "Shared assignment of stable Kafka node IDs to the names of the replicas.";
      };
      node = mkOption {
        type = types.nullOr types.nonEmptyStr;
        default = null;
        description = "Name of this replica in `idr.kafka.replicas.nodes`. Give each instance of the cluster its own name.";
      };
      bootstrapNode = mkOption {
        type = types.nullOr types.nonEmptyStr;
        default = null;
        description = "Replica authorized to initialize the KRaft quorum for a new mesh service. May be null for an existing quorum.";
      };
    };
    clients = mkOption {
      type = types.attrsOf (types.submodule {
        options.psk = mkOption {
          type = top.idr-lib.types.secret;
          description = "WireGuard preshared key between Kafka and this client service.";
        };
      });
      default = {};
      description = "Client services that may connect to the brokers, by their mesh service ID, as principals `User:<id>`. A client's module declares itself here.";
    };
  };

  config = {
    assertions = [
      {
        assertion = !lib.elem config.idr.network.namespace ["root" "physical"];
        message = "Kafka service ${unit} needs a private network namespace. Set idr.mesh.id on a mesh machine or idr.network.join outside the mesh.";
      }
      {
        assertion = mesh.enable || (!cfg.replicas.enable && cfg.clients == {} && cfg.acls == {});
        message = "Enable idr.mesh for Kafka service ${unit} to use replicas, mesh clients or mesh ACLs.";
      }
      {
        assertion = version != null && (!cfg.replicas.enable || lib.versionAtLeast (builtins.elemAt version 1) "4.2");
        message = "idr.kafka of service ${unit} requires Kafka 4.x and Kafka 4.2 or later for replicas.";
      }
      {
        assertion = cfg.port != cfg.controllerPort;
        message = "idr.kafka of service ${unit} needs distinct broker and controller ports.";
      }
      {
        assertion = ownedSet == [];
        message = "idr.kafka.settings of service ${unit} sets module-managed properties: ${lib.concatStringsSep ", " ownedSet}.";
      }
      {
        assertion = secrets == [] || (!lib.elem "idr-credentials" providers && lib.all (key: !lib.hasPrefix "config.providers.idr-credentials." key) (lib.attrNames settings));
        message = "idr.kafka.settings of service ${unit} uses the config provider name idr-credentials reserved for its settings secrets.";
      }
      {
        assertion = !automatic || (ids == [] && cfg.replicas.node == null && cfg.replicas.bootstrapNode == null);
        message = "idr.kafka.replicas.controllers of service ${unit} assigns node IDs automatically. Leave nodes, node and bootstrapNode unset.";
      }
      {
        assertion = !cfg.replicas.enable || automatic || (builtins.length ids >= 3 && lib.allUnique ids);
        message = "idr.kafka.replicas.nodes of service ${unit} needs at least three distinct Kafka node IDs.";
      }
      {
        assertion =
          !cfg.replicas.enable
          || (
            if automatic
            then lib.isAttrs mesh.instanceName
            else lib.isString mesh.instanceName
          );
        message = "Kafka controllers need a generated mesh instance name for automatic IDs and a fixed name for explicit IDs. Leave idr.mesh.instanceName at its default.";
      }
      {
        assertion = !cfg.replicas.enable || automatic || (cfg.replicas.node != null && cfg.replicas.nodes ? ${cfg.replicas.node});
        message = "idr.kafka.replicas.node of service ${unit} must name this replica in idr.kafka.replicas.nodes.";
      }
      {
        assertion = !cfg.replicas.enable || cfg.replicas.bootstrapNode == null || cfg.replicas.nodes ? ${cfg.replicas.bootstrapNode};
        message = "idr.kafka.replicas.bootstrapNode of service ${unit} must name a replica in idr.kafka.replicas.nodes.";
      }
      {
        assertion = !cfg.replicas.enable || (config.idr.dataDirs.default.path or null) != null;
        message = "idr.kafka.replicas of service ${unit} needs idr.dataDirs.default.path on persistent storage.";
      }
      {
        assertion = !cfg.replicas.enable || !mesh.singleton.enable;
        message = "idr.kafka.replicas of service ${unit} needs independent mesh instances.";
      }
      {
        assertion = lib.all (id: id != meshId && builtins.match "[0-9a-f]{12}" id != null) (lib.attrNames cfg.clients);
        message = "idr.kafka.clients of service ${unit} must be keyed by the mesh IDs of other services.";
      }
      {
        assertion = invalidTopics == [];
        message = "idr.kafka.topics of service ${unit} has names that Kafka refuses or keeps for itself: ${lib.concatStringsSep ", " invalidTopics}. A name has 1 to 249 letters, digits, dots, underscores and dashes.";
      }
      {
        assertion = lib.allUnique (map (lib.replaceStrings ["."] ["_"]) topicNames);
        message = "idr.kafka.topics of service ${unit} has names that differ only in dots and underscores, which Kafka refuses.";
      }
      {
        assertion = widerTopics == [];
        message = "idr.kafka.topics of service ${unit} has more replicas than the ${toString brokers} brokers: ${lib.concatStringsSep ", " widerTopics}.";
      }
      {
        assertion = unsafeTopics == [];
        message = "idr.kafka.topics of service ${unit} need more in-sync replicas than they have: ${lib.concatStringsSep ", " unsafeTopics}.";
      }
      {
        assertion = !mesh.enable || strangers == [];
        message = "idr.kafka.acls of service ${unit} name principals that are neither its clients nor the brokers: ${lib.concatStringsSep ", " strangers}.";
      }
      {
        assertion = (mesh.enable && authorization) -> lib.elem ownPrincipal superUsers;
        message = "idr.kafka.settings.\"super.users\" of service ${unit} must keep the brokers' own principal, ${ownPrincipal}.";
      }
      {
        assertion = !mesh.enable || authorization || cfg.acls == {};
        message = "idr.kafka.acls of service ${unit} need the authorizer that settings.\"authorizer.class.name\" removes.";
      }
    ];

    idr.kafka.settings = let
      replicas =
        if cfg.replicas.enable
        then 3
        else 1;
      minIsr =
        if cfg.replicas.enable
        then 2
        else 1;
    in
      lib.mapAttrs (_: mkDefault) (lib.optionalAttrs cfg.replicas.enable {
          # By default a broker exits after a minute without a quorum, and a
          # deployment would take that for a failure.
          "initial.broker.registration.timeout.ms" = 600000;
        }
        // {
          "default.replication.factor" = replicas;
          "min.insync.replicas" = minIsr;
          "offsets.topic.replication.factor" = replicas;
          "transaction.state.log.replication.factor" = replicas;
          "transaction.state.log.min.isr" = minIsr;
          "share.coordinator.state.topic.replication.factor" = replicas;
          "share.coordinator.state.topic.min.isr" = minIsr;
          "controlled.shutdown.enable" = true;
        }
        // lib.optionalAttrs mesh.enable {
          "authorizer.class.name" = "org.apache.kafka.metadata.authorizer.StandardAuthorizer";
        })
      // lib.optionalAttrs mesh.enable {"super.users" = [ownPrincipal];};

    idr.secrets-used = secrets;
    idr.secrets-restarts = lib.unique (map (secret: secret.restartTarget) secrets);

    idr.network.restartOnAddressChange = mkDefault mesh.enable;
    idr.network.units = lib.optional (!mesh.enable && applyAccess) "access";
    idr.mesh = lib.mkIf mesh.enable {
      instanceName = lib.mkIf cfg.replicas.enable (mkDefault (
        if automatic
        then {generate = true;}
        else "kafka-${toString nodeId}"
      ));
      shared = lib.optional cfg.replicas.enable genesis;
      declarations.kafka-access.file = checkedDeclaration;
      declarations.kafka-access.lease = "kafka-access";
      acknowledgements.${genesis} = lib.mkIf rebalance {
        unit = "access";
        lease = "kafka-access";
        removeField = "rebalance";
      };
      units = ["access"];
      peers =
        (lib.mapAttrs (_: client: {
            inherit (client) psk;
            inbound.broker = tcp cfg.port;
          })
          cfg.clients)
        // lib.optionalAttrs cfg.replicas.enable {
          ${meshId} = {
            inherit (cfg.replicas) psk;
            inbound = {
              broker = tcp cfg.port;
              controller = tcp cfg.controllerPort;
            };
          };
        };
      healthChecks.kafka = {
        exec = [broker "ready" parameters kcat];
        timeoutSeconds = 4;
      };
      startupCheck = lib.mkIf cfg.replicas.enable [broker "started" "${parameters}" kcat];
      rolling.enable = mkDefault cfg.replicas.enable;
    };
    idr.telemetry.labels.kafka_cluster = cfg.clusterId;
    idr.telemetry.metrics.kafka = {
      format = "prometheus";
      tcp = {
        address = "127.0.0.1";
        port = cfg.metricsPort;
      };
    };
    idr.telemetry.metrics.access = lib.mkIf applyAccess {
      format = "prometheus";
      file = accessMetrics;
    };
    idr.telemetry.alerts."idr-${instance}".rules = lib.mkIf applyAccess (lib.mapAttrsRecursive (_: mkDefault) alerts);

    configData."server.properties".source = verified;
    process.argv = [broker "start" parameters verified (lib.getExe' cfg.package "kafka-server-start.sh") runtime agent logging];
    systemd.service.serviceConfig = {
      Type =
        if cfg.replicas.enable
        then "notify"
        else "exec";
      NotifyAccess = lib.mkIf cfg.replicas.enable "all";
      # The preparation reads the mesh address with iproute2.
      RestrictAddressFamilies = ["AF_UNIX" "AF_INET" "AF_INET6" "AF_NETLINK"];
      MemoryDenyWriteExecute = false;
      ExecStartPre =
        lib.optionals (bootstrap != null) [
          "${broker} reserve ${parameters}"
          "+${broker} propose ${parameters}"
        ]
        ++ lib.optional (!automatic) "${broker} prepare ${parameters} ${verified}";
      LoadCredential = map (secret: "${credentialName secret}:${toString secret.path}") secrets;
      StateDirectory = instance;
      StateDirectoryMode = "0700";
      # The mode applies to the mesh's readiness directory as well, which its
      # agent must read. UMask keeps Kafka's own runtime files private.
      RuntimeDirectory = [instance];
      WorkingDirectory = state;
      TimeoutStartSec = "infinity";
      TimeoutStopSec = "2min";
    };
    # The storage tool and the broker load the principal builder.
    systemd.service.environment.CLASSPATH = jar;
    systemd.services.access = lib.mkIf applyAccess {
      description = "Declared topics and ACLs of Kafka ${unit}";
      after = ["${unit}.service"];
      wantedBy = lib.optional (!mesh.enable) "${unit}.service";
      partOf = lib.optional (!mesh.enable) "${unit}.service";
      serviceConfig = {
        Type = "exec";
        MemoryDenyWriteExecute = false;
        ExecStart = lib.escapeShellArgs [java "-Xmx96m" "-Dlog4j2.configurationFile=${accessLogging}" "-cp" "${jar}:${cfg.package}/libs/*" "idr.kafka.Access" "run" accessParameters];
        RuntimeDirectory = "${instance}-access";
      };
    };
  };
}
