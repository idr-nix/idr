# RabbitMQ members resolve one another in the mesh's hosts file. It includes
# members still starting, while ordinary mesh DNS answers only with ready ones.
top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkOption types;
  inherit (top.idr-lib) isSecret;
  cfg = config.idr.rabbitmq;
  mesh = config.idr.mesh;
  # Service modules receive no pkgs; the service manager's package tells the
  # machine's system.
  inherit (systemdPackage.stdenv.hostPlatform) system;
  pkgs = top.inputs.nixpkgs.legacyPackages.${system};
  unit = config.systemd.unitName or (baseNameOf (dirOf config.configData."rabbitmq-cli.json".path));
  # The broker and its definitions unit share the dynamic user, whose name
  # has at most 31 characters.
  user = top.idr-lib.boundedName {
    prefix = "rabbitmq-";
    name = unit;
    preferred = unit;
    valid = "[A-Za-z_][A-Za-z0-9_-]*";
  };
  runtime = "/run/${unit}";
  credentials = "/run/credentials/${unit}.service";
  secretType = top.idr-lib.types.secret;
  clustered = cfg.cluster.enable && mesh.enable;
  meshClients = lib.filterAttrs (_: client: client.meshId != null && client.psk != null) cfg.clients;
  gateways =
    if mesh.enable
    then cfg.gateways
    else {};
  nodeFile = "${runtime}/node.env";
  bootstrap = "rabbitmq-bootstrap";
  streamAddress = "$(<${runtime}/stream-host)";
  prepareArgs =
    if !mesh.enable
    then " --local"
    else lib.optionalString ((settings."stream.advertised_host" or null) == streamAddress) " --stream ${mesh.id}";

  settings = lib.filterAttrs (_: value: value != null) cfg.settings;
  # The ports of a kind of listener, as RabbitMQ takes them from the settings:
  # all `<prefix>.<name>`, or its default when there are none.
  listenerPorts = prefix: default: let
    keys = lib.filter (lib.hasPrefix "${prefix}.") (lib.attrNames settings);
    portOf = value:
      if lib.isInt value
      then value
      else lib.toInt (lib.last (lib.splitString ":" value));
  in
    if settings.${prefix} or null == "none"
    then []
    else if keys == []
    then lib.optional (default != null) default
    else map (key: portOf settings.${key}) keys;
  amqpPorts = listenerPorts "listeners.tcp" 5672;
  tlsPorts = listenerPorts "listeners.ssl" null;
  streams = lib.elem "rabbitmq_stream" cfg.plugins || lib.elem "rabbitmq_stream_management" cfg.plugins;
  streamPorts = lib.optionals streams (listenerPorts "stream.listeners.tcp" 5552 ++ listenerPorts "stream.listeners.ssl" null);
  clientPorts = map (port: {
    proto = "tcp";
    inherit port;
  }) (lib.unique (amqpPorts ++ tlsPorts ++ streamPorts));
  # Stream replicas listen in osiris' port range, by default 6000-6500.
  replicationPorts = let
    min = settings."stream.replication.port_range.min" or null;
    max = settings."stream.replication.port_range.max" or null;
  in
    if min == null && max == null
    then {
      from = 6000;
      to = 6500;
    }
    else if max == null
    then {
      from = min;
      to = min + 500;
    }
    else if min == null
    then {
      from = max - 500;
      to = max;
    }
    else {
      from = min;
      to = max;
    };

  # A secret in the settings reaches RabbitMQ as a credential: cuttlefish
  # reads a value `$(<file)` from the file, and a key that names a file takes
  # the credential's path.
  settingSecrets = lib.filterAttrs (_: isSecret) settings;
  credentialOf = key: "setting-${key}";
  render = key: value:
    if isSecret value
    then
      if lib.hasSuffix "file" (lib.last (lib.splitString "." key))
      then "${credentials}/${credentialOf key}"
      else "$(<${credentials}/${credentialOf key})"
    else if lib.isBool value
    then lib.boolToString value
    else if lib.isPath value
    then "${value}"
    else toString value;
  conf = pkgs.writeText "rabbitmq.conf" (lib.concatStrings (lib.mapAttrsToList (key: value: "${key} = ${render key value}\n") settings));
  advanced = pkgs.writeText "advanced.config" (
    if cfg.advancedConfig == ""
    then "[].\n"
    else cfg.advancedConfig
  );
  enabledPlugins = pkgs.writeText "enabled_plugins" "[${lib.concatStringsSep "," cfg.plugins}].\n";
  # The boot-time import reads nothing, so that no declaration can stop a
  # node. Its presence keeps RabbitMQ from creating `guest` and `/`.
  emptyDefinitions = pkgs.writeText "rabbitmq-boot-definitions.json" "{}";
  hosts =
    if mesh.enable
    then ''{hosts_file, "/run/idr-mesh/peers/${mesh.id}.hosts"}.''
    else ''{host, {0,0,0,0,0,0,0,1}, ["localhost"]}.'';
  inetrc = pkgs.writeText "rabbitmq-inetrc" ''
    ${hosts}
    {lookup, [file, native]}.
    {inet6, true}.
  '';

  # What RabbitMQ's programs need to reach the node: its name, the host table
  # and IPv6 distribution, and the cookie in HOME.
  cliEnvironment = {
    HOME = runtime;
    RABBITMQ_MNESIA_BASE = "/var/lib/${unit}";
    RABBITMQ_ENABLED_PLUGINS_FILE = enabledPlugins;
    RABBITMQ_PLUGINS_DIR = lib.concatStringsSep ":" (["${cfg.package}/plugins"] ++ map (dir: "${dir}") cfg.pluginDirs);
    RABBITMQ_CTL_ERL_ARGS = "-proto_dist inet6_tcp";
    ERL_INETRC = inetrc;
  };

  # Only these objects can be removed when they leave the configuration.
  managed = {
    users = ["name"];
    global_parameters = ["name"];
    permissions = ["user" "vhost"];
    topic_permissions = ["user" "vhost" "exchange"];
    policies = ["vhost" "name"];
    parameters = ["vhost" "component" "name"];
  };
  identities =
    lib.mapAttrs (_: fields: map lib.singleton fields) managed
    // {
      vhosts = "name";
      queues = [["vhost"] ["name"]];
      exchanges = [["vhost"] ["name"]];
      # Arguments distinguish bindings even with the same routing key.
      bindings = "_id";
    };
  inherit
    (top.idr-lib.types.jsonMergedBy {
      description = "list of RabbitMQ definitions, merged by their identities";
      atomTypes = [top.idr-lib.types.settingsSecret];
      key = loc: let
        place = lib.takeEnd 3 loc;
      in
        if lib.length place == 3 && lib.take 2 place == ["rabbitmq" "definitions"]
        then identities.${lib.last place} or null
        else null;
    })
    json
    jsonList
    ;
  isObject = value: lib.isAttrs value && !(value ? outPath) && !(isSecret value);
  found = value:
    if isSecret value
    then [value]
    else if isObject value
    then lib.concatMap found (lib.attrValues value)
    else if lib.isList value
    then lib.concatMap found value
    else [];
  # Merge manual definitions as before. Rotation owns all three user
  # identities, so an additional raw definition cannot change just one.
  fixed = lib.filterAttrs (_: client: client.rotation == null) cfg.clients;
  rotating = lib.filterAttrs (_: client: client.rotation != null) cfg.clients;
  rotation = client: top.idr-lib.rotatingLogin client.rotation client.password;
  rotations = lib.mapAttrs (_: client: let
    login = rotation client;
  in {inherit (login) generation user nextUser previousUser expires;})
  rotating;
  rotationDeclaration = pkgs.writeText "rabbitmq-logins.json" (builtins.toJSON {
    version = 1;
    inherit rotations;
  });
  manualPasswords = name: client: client.otherPasswords // {${name} = client.password;};
  logins = clients:
    lib.concatLists (lib.mapAttrsToList (name: client:
      lib.mapAttrsToList (user: password: {
        name = user;
        inherit password client;
      })
      (
        if client.rotation == null
        then manualPasswords name client
        else (rotation client).passwords
      ))
    clients);
  usersOf = map ({
    name,
    password,
    client,
  }:
    removeAttrs client ["_module" "meshId" "psk" "permissions" "module" "activeUser" "otherPasswords" "rotation"] // {inherit name password;});
  permissionsOf = lib.concatMap ({
    name,
    client,
    ...
  }:
    lib.mapAttrsToList (vhost: permission: {
      user = name;
      inherit vhost;
      inherit (permission) configure write read;
    })
    client.permissions);
  rollingLogins = logins rotating;
  reserved = map (login: login.name) rollingLogins;
  definitions =
    cfg.definitions
    // {
      users = map (user: {tags = [];} // user) ((cfg.definitions.users or []) ++ usersOf rollingLogins);
      permissions = (cfg.definitions.permissions or []) ++ permissionsOf rollingLogins;
    }
    // lib.optionalAttrs (rotating != {}) {"_idr_login_rotation" = rotations;};
  definitionSecrets = lib.unique (found definitions);
  # A secret's input to the generator, by its file.
  inputOf = secret: "S_${builtins.substring 0 16 (builtins.hashString "sha256" (toString secret.path))}";
  marked = value:
    if isSecret value
    then {"$idr-secret" = inputOf value;}
    else if isObject value
    then lib.mapAttrs (_: marked) value
    else if lib.isList value
    then map marked value
    else value;
  template = pkgs.writeText "rabbitmq-definitions.json" (builtins.toJSON (marked definitions));
  generator = pkgs.writers.writeNu "rabbitmq-definitions" (builtins.readFile ./definitions.nu);
  apply = pkgs.writers.writeNu "rabbitmq-apply" (builtins.readFile ./broker.nu + builtins.readFile ./apply.nu);
  reload = pkgs.writers.writeNu "rabbitmq-reload" (builtins.readFile ./broker.nu + builtins.readFile ./reload.nu);
  admin = "${top.self.packages.${system}.idr-rabbitmq}/bin/idr-rabbitmq";
  server = "${cfg.package}/sbin/rabbitmq-server";
  declared = config.idr.secrets.definitions;
  cookies = config.idr.secrets.cookies;
  # The Prometheus plugin takes either an ip:port listener or separate
  # tcp.ip and tcp.port settings. Its TLS listener can run alongside it.
  prometheus = let
    listener = settings."prometheus.tcp.listener" or null;
    parts =
      if lib.isString listener
      then builtins.match "(.+):([0-9]+)" listener
      else null;
    host =
      settings."prometheus.tcp.ip" or (
        if parts == null
        then "127.0.0.1"
        else lib.head parts
      );
    port =
      settings."prometheus.tcp.port" or (
        if parts == null
        then 15692
        else lib.last parts
      );
    path = settings."prometheus.path" or "/metrics";
    address =
      if lib.isString host
      then top.idr-lib.listenerAddress (lib.removePrefix "[" (lib.removeSuffix "]" host))
      else null;
  in
    if
      lib.elem "rabbitmq_prometheus" cfg.plugins
      && (listener == null || parts != null)
      && lib.elem (settings."prometheus.authentication.enabled" or false) [false "false"]
      && address != null
      && lib.isString path
      && (lib.isInt port || lib.isString port)
    then {
      inherit address path;
      port =
        if lib.isInt port
        then port
        else lib.toIntBase10 port;
    }
    else null;
  managementPort = let
    port = settings."management.tcp.port" or 15672;
  in
    if lib.isInt port
    then port
    else lib.toInt port;
  amqpCluster = "${mesh.id}-amqp";
  managementCluster = "${mesh.id}-management";
in {
  _class = "service";
  key = toString ./service-module.nix;
  imports = [
    (top.idr-lib.blockSecretRotation "RabbitMQ on ${unit} must retain its previous Erlang cookie until all members have changed."
      (lib.optional (clustered && ((cfg.previousCookie.source.previousOf.path or null) != cfg.cookie.path || (cfg.previousCookie.source.retainFor or 0) <= 86400)) cfg.cookie))
    (top.idr-lib.blockSecretRotation "RabbitMQ on ${unit} needs client rotation to replace generated passwords. Clients using a manual login can still need its preceding value."
      (map (login: login.password) (logins fixed)))
    top.self.modules.service.preset
    (lib.modules.importApply ../mesh/service-module.nix top)
    top.self.modules.service.telemetry
    (lib.modules.importApply ./alerts.nix {inherit unit;})
    top.self.modules.service.envoy-gateways
    # Only the clients' services set them; declared here too, so that the
    # option reference lists them.
    (lib.modules.importApply ./client-options.nix top)
  ];

  options.idr.rabbitmq = {
    package = lib.mkPackageOption pkgs "rabbitmq-server" {};

    cluster.enable = lib.mkEnableOption "automatic RabbitMQ cluster formation and joining over the mesh";
    cluster.growStreams = mkOption {
      type = types.bool;
      default = true;
      description = "Add a replica of each existing stream to a fresh member when it joins the cluster.";
    };

    cookie = mkOption {
      type = secretType;
      description = ''
        Erlang cookie of the members and of RabbitMQ's programs, the same on
        every member. A changed cookie applies by a reload.
      '';
    };

    previousCookie = mkOption {
      type = types.nullOr secretType;
      default = null;
      description = "Previous cookie during cluster rotation, for members that start before all members have the new cookie.";
    };

    gateways = mkOption {
      type = types.attrsOf (types.submodule {
        options.amqp = mkOption {
          type = types.bool;
          default = false;
          description = "Serve AMQP over TLS on this gateway's amqps listener.";
        };
        options.management = mkOption {
          type = types.listOf types.str;
          default = [];
          example = ["mq.example.com"];
          description = "Domains at which the gateway's route table leads to the management plugin's UI and HTTP API on any member.";
        };
      });
      default = {};
      description = ''
        Ingress gateways of `idr.envoy.gateways`, by their names there, that
        lead people to the broker: AMQP 0-9-1 to any member, with TLS that
        the ingress ends at each name of the entry's `ingress.certificates`
        on its `amqps` listener, and the management plugin at `management`.
      '';
    };

    clients = mkOption {
      type = types.attrsOf (types.submodule ({name, ...}: let
        client = cfg.clients.${name};
      in {
        freeformType = types.attrsOf json;
        options = {
          meshId = mkOption {
            type = types.nullOr (types.strMatching "[0-9a-f]{12}");
            default = null;
            description = "Mesh ID of the application. Omit it and psk for a local client in the broker's network namespace.";
          };
          psk = mkOption {
            type = types.nullOr secretType;
            default = null;
            description = "WireGuard preshared key between the broker and the client's service.";
          };
          rotation = top.idr-lib.loginRotationOption;
          activeUser = mkOption {
            type = types.nullOr types.nonEmptyStr;
            default = null;
            apply = selected:
              if client.rotation == null
              then
                if selected == null
                then name
                else selected
              else if selected != null
              then throw "RabbitMQ client ${name}: omit activeUser when rotation selects the login."
              else (rotation client).user;
            description = "Login used by the application. Null selects the client's name or the current generated login. Set a login from `otherPasswords` for manual rotation.";
          };
          otherPasswords = mkOption {
            type = types.attrsOf secretType;
            default = {};
            description = "Additional logins by user name with the same permissions and tags, for overlapping password rotations.";
          };
          password = mkOption {
            type = secretType;
            description = "Password for the login named after the client.";
          };
          tags = mkOption {
            type = types.listOf types.str;
            default = [];
            example = ["monitoring"];
            description = "Tags of the client's user.";
          };
          permissions = mkOption {
            type = types.attrsOf (types.submodule {
              options = lib.genAttrs ["configure" "write" "read"] (operation:
                mkOption {
                  type = types.str;
                  default = "^$";
                  description = "Regular expression for the names of the resources that the user may ${operation}; by default none.";
                });
            });
            default = {};
            example = {
              orders = {
                configure = "^orders\\.";
                write = ".*";
                read = "^orders\\.";
              };
            };
            description = "The user's permissions, by vhost. Each vhost named here is declared.";
          };
          module = mkOption {
            type = types.deferredModule;
            readOnly = true;
            description = ''
              Module for the client's service to import. It supplies the
              password and sets `idr.rabbitmq-client.<name>`. With `meshId`
              it also peers the services, and both the PSK and password
              must have sources that the application's machine can read.
            '';
          };
        };
        config.module = lib.modules.importApply ./client.nix {
          inherit top name;
          client = {
            inherit (client) psk meshId;
            user = client.activeUser;
            rotating = client.rotation != null;
            password =
              if client.rotation != null
              then client.password
              else (manualPasswords name client).${client.activeUser} or (throw "RabbitMQ client ${name} has no password for ${client.activeUser}.");
          };
          broker = {
            inherit (mesh) id;
            inherit unit;
            inherit (config.idr.network) namespace;
            peer = mesh.peers.${client.meshId}.module or (throw "Enable the mesh on ${unit} and set idr.rabbitmq.clients.${name}.psk for this mesh client.");
            port = lib.head (amqpPorts ++ [null]);
            tlsPort = lib.head (tlsPorts ++ [null]);
          };
        };
      }));
      default = {};
      description = ''
        Services that connect to the broker, each with its own login.
        The broker opens its AMQP and stream listeners to each mesh client.
        Further attributes go into the user's definition as they are, such
        as `limits`. A client that leaves the configuration loses its user.
      '';
    };

    vhosts = mkOption {
      type = types.attrsOf (types.attrsOf json);
      default = {};
      example = {
        orders.metadata.default_queue_type = "quorum";
      };
      description = ''
        Vhosts by name; those that the clients' `permissions` name need no
        entry. Their attributes go into the vhost's definition as they are,
        such as `description`, `tags` or `metadata.default_queue_type`.
        A vhost's limits are an entry of `definitions.parameters` with
        `component = "vhost-limits"` and `name = "limits"`.
      '';
    };

    definitions = mkOption {
      type = types.attrsOf jsonList;
      apply = values:
        values
        // lib.optionalAttrs (values ? bindings) {
          bindings = map (binding: removeAttrs binding ["_id"]) values.bindings;
        };
      default = {};
      example = lib.literalExpression ''
        {
          queues = [{vhost = "orders"; name = "orders.jobs"; durable = true; arguments."x-queue-type" = "quorum";}];
        }
      '';
      description = ''
        Further definitions in RabbitMQ's format, by kind, as
        `rabbitmqctl export_definitions` writes them: `queues`, `exchanges`,
        `bindings`, `policies`, `parameters`, `global_parameters`,
        `topic_permissions`, and also `users`, `vhosts` and `permissions`.
        Entries merge by RabbitMQ's identity, such as a queue's vhost and
        name. Bindings merge only by an explicit `_id`, omitted from the file.
        A secret can stand for any value, such as a user's `password`.
        Users, permissions, topic permissions, policies, parameters and global
        parameters that leave the configuration are removed; vhosts,
        exchanges, queues and bindings stay.
      '';
    };

    settings = mkOption {
      type = types.attrsOf (types.nullOr (types.oneOf [types.bool types.int types.float types.str types.path top.idr-lib.types.settingsSecret]));
      default = {};
      example = {
        "vm_memory_high_watermark.absolute" = "2GiB";
        "listeners.ssl.default" = 5671;
      };
      description = ''
        `rabbitmq.conf`, by dotted key. `null` drops a default of the module.
        A secret becomes its content, or its path under a key whose last part
        ends in `file`, such as `ssl_options.keyfile`.
      '';
    };

    advancedConfig = mkOption {
      type = types.lines;
      default = "";
      description = "`advanced.config`, in Erlang terms, for what `settings` cannot express.";
    };

    plugins = mkOption {
      type = types.listOf types.str;
      default = [];
      example = ["rabbitmq_prometheus" "rabbitmq_stream"];
      description = "Plugins to enable, by their names.";
    };

    pluginDirs = mkOption {
      type = types.listOf types.path;
      default = [];
      description = "Further directories with plugins, besides the package's own, for plugins that it lacks.";
    };
  };

  config = {
    assertions = [
      {
        assertion = mesh.enable || !lib.elem config.idr.network.namespace ["root" "physical"];
        message = "RabbitMQ service ${unit} needs a private network namespace. Set idr.mesh.id on a mesh machine or idr.network.join outside the mesh.";
      }
      {
        assertion = lib.all (client: (client.meshId == null) == (client.psk == null)) (lib.attrValues cfg.clients);
        message = "Set meshId and psk together for each mesh client of RabbitMQ service ${unit}.";
      }
      {
        assertion = mesh.enable || (!cfg.cluster.enable && meshClients == {} && cfg.gateways == {});
        message = "RabbitMQ service ${unit} requires the mesh for automatic clustering, mesh clients and Envoy gateways.";
      }
      {
        assertion = lib.all (param: param.name or null != "idr-declared") (cfg.definitions.global_parameters or []);
        message = "RabbitMQ global parameter idr-declared is reserved for definition ownership.";
      }
      {
        assertion = lib.all (name: let client = cfg.clients.${name}; in (manualPasswords name client) ? ${client.activeUser}) (lib.attrNames fixed);
        message = "RabbitMQ clients of ${unit} must select their own name or a login from otherPasswords as activeUser.";
      }
      {
        assertion =
          lib.allUnique (map (login: login.name) (logins cfg.clients))
          && lib.all (name: !(cfg.clients.${name}.otherPasswords ? ${name})) (lib.attrNames cfg.clients);
        message = "RabbitMQ clients of ${unit} need distinct login names, including otherPasswords.";
      }
      {
        assertion = lib.all (client: client.otherPasswords == {} && client.activeUser == (rotation client).user) (lib.attrValues rotating);
        message = "RabbitMQ login rotation on ${unit} chooses activeUser and reserves its three names. Omit otherPasswords and activeUser.";
      }
      {
        assertion =
          !(cfg.definitions ? _idr_login_rotation)
          && lib.all (u: !(lib.elem u.name reserved)) (cfg.definitions.users or [])
          && lib.all (p: !(lib.elem p.user reserved)) ((cfg.definitions.permissions or []) ++ (cfg.definitions.topic_permissions or []));
        message = "RabbitMQ on ${unit}: use client permissions for rotating logins. Their users and permissions cannot also be defined in definitions.";
      }
      {
        assertion = lib.all (gateway: gateway.amqp || gateway.management != []) (lib.attrValues cfg.gateways);
        message = "Select amqp or management for each RabbitMQ gateway of ${unit}.";
      }
      {
        assertion = lib.all (gateway: !gateway.amqp) (lib.attrValues cfg.gateways) || amqpPorts != [];
        message = "idr.rabbitmq.gateways of service ${unit} lead to AMQP without TLS on the mesh, which `listeners.tcp` turns off.";
      }
      {
        assertion = lib.all (gateway: gateway.management == []) (lib.attrValues cfg.gateways) || lib.elem "rabbitmq_management" cfg.plugins;
        message = "idr.rabbitmq.gateways of service ${unit} lead to the management UI, which needs the plugin rabbitmq_management.";
      }
      {
        assertion = !mesh.enable || lib.isAttrs mesh.instanceName;
        message = "RabbitMQ service ${unit} needs a generated mesh instance name so a new disk cannot reuse a previous member's identity.";
      }
      {
        assertion = !clustered || (mesh.peers.${mesh.id}.psk or null) != null;
        message = "idr.rabbitmq.cluster of service ${unit}: the members of a cluster reach each other with idr.mesh.peers.<id>.psk.";
      }
    ];

    # With an explicit seed the bundled backend needs no Kubernetes API.
    # Unlike classic_config it cannot choose the joining node as a new seed.
    idr.rabbitmq.plugins = lib.mkIf clustered ["rabbitmq_peer_discovery_k8s"];
    idr.telemetry.metrics.rabbitmq = lib.mkIf (prometheus != null) {
      format = "prometheus";
      tcp = prometheus;
    };

    idr.rabbitmq.settings = {
      "cluster_formation.peer_discovery_backend" = lib.mkIf clustered "rabbit_peer_discovery_k8s";
      "cluster_formation.k8s.seed_node" = lib.mkIf clustered "$(<${runtime}/seed)";

      "definitions.import_backend" = lib.mkDefault "local_filesystem";
      "definitions.local.path" = lib.mkDefault "${emptyDefinitions}";
      # Quorum queues regain replicas once members join or are replaced: CMR
      # grows none without a target.
      "quorum_queue.continuous_membership_reconciliation.enabled" = lib.mkDefault true;
      "quorum_queue.continuous_membership_reconciliation.target_group_size" = lib.mkDefault 3;
      # Stream replicas reach each other over the mesh, which has IPv6 only.
      "stream.replication.address_family" = lib.mkDefault "inet6";
      "stream.advertised_host" = lib.mkIf streams (lib.mkDefault (
        if mesh.enable
        then streamAddress
        else "localhost"
      ));
    };

    idr.rabbitmq.definitions = {
      users = usersOf (logins fixed);
      permissions = permissionsOf (logins fixed);
      vhosts =
        lib.mapAttrsToList (name: vhost: vhost // {inherit name;}) cfg.vhosts
        ++ lib.concatMap (client: map (name: {inherit name;}) (lib.attrNames client.permissions)) (lib.attrValues cfg.clients);
    };

    idr.envoy.gateways =
      lib.mapAttrs (name: gateway: {
        ingress = {
          tlsListeners = lib.mkDefault (lib.optional gateway.amqp "amqps" ++ lib.optionals (gateway.management != []) ["https" "http3"]);
          envoy = {
            meshClusters =
              lib.optionalAttrs gateway.amqp {
                ${amqpCluster} = {
                  peer = mesh.id;
                  port = lib.head amqpPorts;
                };
              }
              // lib.optionalAttrs (gateway.management != []) {
                ${managementCluster} = {
                  peer = mesh.id;
                  port = managementPort;
                };
              };
            resources = {
              listeners =
                lib.optional gateway.amqp
                {
                  name = "amqps";
                  filter_chains = map (certificate: {
                    name = certificate;
                    transport_socket = {
                      name = "envoy.transport_sockets.tls";
                      typed_config = {
                        "@type" = "type.googleapis.com/envoy.extensions.transport_sockets.tls.v3.DownstreamTlsContext";
                        common_tls_context.tls_certificate_sds_secret_configs = [{name = certificate;}];
                      };
                    };
                    filters = [
                      {
                        name = "envoy.filters.network.tcp_proxy";
                        typed_config = {
                          "@type" = "type.googleapis.com/envoy.extensions.filters.network.tcp_proxy.v3.TcpProxy";
                          stat_prefix = amqpCluster;
                          cluster = amqpCluster;
                        };
                      }
                    ];
                  }) (lib.attrNames config.idr.envoy.gateways.${name}.ingress.certificates);
                };
              routes = lib.optional (gateway.management != []) {
                name = config.idr.envoy.gateways.${name}.ingress.routes;
                virtual_hosts = [
                  {
                    name = managementCluster;
                    domains = gateway.management;
                    routes = [
                      {
                        match.prefix = "/";
                        route.cluster = managementCluster;
                      }
                    ];
                  }
                ];
              };
            };
          };
        };
      })
      gateways;

    idr.mesh = lib.mkIf mesh.enable {
      instanceName = lib.mkDefault {generate = true;};
      # Reserve the founder before clustering so fresh members wait for the
      # broker holding the data even if they start before its deployment.
      initialInstance = bootstrap;
      healthChecks.amqp = lib.mkIf (amqpPorts ++ tlsPorts != []) {
        tcp.port = lib.mkDefault (lib.head (amqpPorts ++ tlsPorts));
      };
      # A member can be active before it serves, so one without AMQP needs
      # another check.
      healthChecks.broker = lib.mkIf (clustered && amqpPorts ++ tlsPorts == []) {
        exec = ["${cfg.package}/sbin/rabbitmq-diagnostics" "check_running"];
        intervalSeconds = 10;
        timeoutSeconds = 30;
      };
      startupCheck = lib.mkIf clustered ["${reload}" "startup" "${./startup.erl}"];
      rolling = {
        enable = lib.mkDefault true;
        # The broker's stop closes its connections itself.
        drainSeconds = lib.mkDefault 10;
        restartCheck = lib.mkDefault (
          if clustered
          then ["${reload}" "restart-check" runtime admin unit]
          else [admin unit "rabbitmq-upgrade" "await_online_quorum_plus_one" "--timeout" "60"]
        );
      };
      units = ["definitions"];
      # Also publish an empty set so removing the last rotating client
      # supersedes earlier members' declarations.
      declarations.rabbitmq-logins = lib.mkIf clustered {file = rotationDeclaration;};
      # A definition per client, so that clients of one service must agree on
      # its PSK.
      peers = lib.mkMerge (lib.mapAttrsToList (_: client: {
          ${client.meshId} = {
            inherit (client) psk;
            inbound = top.idr-lib.portRules clientPorts;
          };
        })
        meshClients
        # Gateways reach AMQP and the management plugin.
        ++ lib.mapAttrsToList (name: gateway: {
          ${config.idr.envoy.gateways.${name}.id}.inbound = {
            amqp = lib.mkIf gateway.amqp {
              proto = "tcp";
              port = lib.head amqpPorts;
            };
            management = lib.mkIf (gateway.management != []) {
              proto = "tcp";
              port = managementPort;
            };
          };
        })
        gateways
        ++ [
          # EPMD, distribution and stream replication between the members,
          # and the distribution of RabbitMQ's programs, which other members
          # answer when a command, such as list_queues, asks all of them.
          (lib.mkIf clustered {
            ${mesh.id}.inbound = {
              epmd = {
                proto = "tcp";
                port = 4369;
              };
              distribution = {
                proto = "tcp";
                port = 25672;
              };
              replication = {
                proto = "tcp";
                port = replicationPorts;
              };
              cli = {
                proto = "tcp";
                port = {
                  from = 35672;
                  to = 35682;
                };
              };
            };
          })
        ]);
    };

    idr.network.units = lib.optional (!mesh.enable) "definitions";
    idr.stateDirectories.default = "/var/lib/private/${unit}";

    idr.rabbitmq.previousCookie = lib.mkIf (clustered && top.idr-lib.rotatingPassword cfg.cookie) (lib.mkDefault {
      previousOf = cfg.cookie;
      retainFor = 172800;
    });
    idr.secrets.cookies = {
      secrets = {CURRENT = cfg.cookie;} // lib.optionalAttrs (cfg.previousCookie != null) {PREVIOUS = cfg.previousCookie;};
      template = "$CURRENT" + lib.optionalString (cfg.previousCookie != null) "\n$PREVIOUS";
    };
    idr.secrets.definitions = {
      secrets = lib.listToAttrs (map (secret: lib.nameValuePair (inputOf secret) secret) definitionSecrets);
      exec = lib.concatStringsSep " " ([generator template] ++ map inputOf definitionSecrets);
    };
    idr.secrets-used = [cfg.cookie] ++ lib.optional (cfg.previousCookie != null) cfg.previousCookie ++ lib.attrValues settingSecrets ++ definitionSecrets;
    # RabbitMQ reads its settings at start; the node takes a new cookie live.
    idr.secrets-restarts = lib.mapAttrsToList (_: secret: secret.restartTarget) settingSecrets;
    idr.secrets-reloads = [cookies.reloadTarget];
    idr.secrets-restarts-units.definitions = [declared.restartTarget];

    configData = {
      # For idr-rabbitmq and the definitions unit.
      "rabbitmq-cli.json".text = builtins.toJSON {
        version = 1;
        bin = "${cfg.package}/sbin";
        environment = cliEnvironment;
        peers =
          if clustered
          then "/run/idr-mesh/peers/${mesh.id}.json"
          else null;
        inherit managed;
        loginCheck = lib.optionals clustered mesh.declarations.rabbitmq-logins.check;
        rotate = "${./rotate.erl}";
      };
    };

    process.argv =
      if clustered
      then ["${reload}" "run" server]
      else [server];

    systemd.service = {
      description = "RabbitMQ broker ${unit}";
      path = [cfg.package systemdPackage];
      environment =
        cliEnvironment
        // {
          IDR_COOKIES = cookies.path;
          RABBITMQ_CONFIG_FILE = conf;
          IDR_RABBITMQ_PEERS = lib.mkIf clustered "/run/idr-mesh/peers/${mesh.id}.json";
          IDR_RABBITMQ_BOOTSTRAP = lib.mkIf clustered "/run/idr-mesh/shared/${mesh.id}/${bootstrap}.json";
          IDR_RABBITMQ_GROW_STREAMS = lib.mkIf (clustered && cfg.cluster.growStreams) "1";
          RABBITMQ_ADVANCED_CONFIG_FILE = advanced;
          RABBITMQ_LOGS = "-";
          RABBITMQ_LOG_BASE = runtime;
          RABBITMQ_DIST_PORT = "25672";
          # Leaves RABBITMQ_SERVER_ADDITIONAL_ERL_ARGS, upstream's variable
          # for further flags of the VM, to the role.
          RABBITMQ_SERVER_START_ARGS = "-proto_dist inet6_tcp";
          ERL_EPMD_ADDRESS = "::";
        };
      serviceConfig = {
        Type = "notify";
        NotifyAccess = "all";
        MemoryDenyWriteExecute = false;
        User = user;
        StateDirectory = unit;
        StateDirectoryMode = "0700";
        # HOME, with the cookie: out of the data directory and its snapshots.
        # Its mode stays the default, as it would be that of the mesh's
        # readiness directory too, which the mesh's agent reads; UMask keeps
        # the cookie to the broker.
        RuntimeDirectory = [unit];
        SupplementaryGroups = [cookies.group declared.group];
        LoadCredential = lib.mapAttrsToList (key: secret: "${credentialOf key}:${secret.path}") settingSecrets;
        EnvironmentFile = "-${nodeFile}";
        ExecStartPre = "${reload} prepare${prepareArgs}";
        ExecStop = "${reload} stop";
        ExecReload = "${reload} reload ${./rotate.erl}";
        LimitNOFILE = 65536;
        # As nixpkgs: recovering many queues at boot takes long, and a
        # killed start would begin again.
        TimeoutStartSec = "1h";
        TimeoutStopSec = "5min";
      };
    };

    # Runs after every start of the broker, and whenever the declared
    # definitions change. Its failure fails a deployment but leaves the
    # broker running.
    systemd.services.definitions = {
      description = "Declared definitions of RabbitMQ ${unit}";
      wantedBy = lib.optional (!mesh.enable) "${unit}.service";
      after = ["${unit}.service" declared.restartTarget];
      wants = [declared.restartTarget];
      partOf = ["${unit}.service"];
      # Started after the deployment's restarts, so that it applies to the
      # broker that a restart of the same deployment brings, such as one
      # with a newly enabled plugin. The broker keeps the workload's
      # namespace meanwhile.
      stopIfChanged = true;
      path = [cfg.package systemdPackage];
      environment = cliEnvironment;
      serviceConfig = {
        Type =
          if clustered
          then "notify"
          else "oneshot";
        NotifyAccess = lib.mkIf clustered "all";
        RemainAfterExit = true;
        # A transient failure heals. While it waits to try again, a
        # deployment reports it failed, also one that changes nothing, which
        # would otherwise find it reset and pass.
        Restart = "on-failure";
        RestartSec = "30s";
        MemoryDenyWriteExecute = false;
        User = user;
        EnvironmentFile = nodeFile;
        ExecStart = "${apply} ${declared.path} ${./reconcile.erl} ${config.configData."rabbitmq-cli.json".path}";
        TimeoutStartSec = "10min";
      };
    };
  };
}
