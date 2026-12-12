# A service that uses Kafka declares the brokers here, with the topics and
# ACL bindings that it needs, and the brokers' service imports the module
# that each declaration gives.
top: {
  config,
  lib,
  ...
}: let
  inherit (lib) mkOption types;
  kafkaTypes = import ./types.nix {inherit lib;};
  client = config.idr.mesh;
  brokersModule = id: declared: {
    config,
    options,
    ...
  }: let
    target = config.idr.mesh;
    path = "idr.kafkaClients.${id} of service ${toString client.id}";
    isKafka = options ? idr.kafka.topics;
    selected = isKafka && target.id == id && client.ipv6Prefix != null && target.ipv6Prefix == client.ipv6Prefix;
  in {
    _file = path;
    config = lib.mkMerge [
      {
        assertions = [
          {
            assertion = selected;
            message = "The service with mesh ID ${toString target.id} in mesh ${toString target.ipv6Prefix} imports the module of ${path}, which is for the Kafka service ${id} in mesh ${toString client.ipv6Prefix}.";
          }
          {
            assertion = !isKafka || config.idr.kafka.port == declared.port;
            message = "${path} reaches the brokers on port ${toString declared.port}, but their idr.kafka.port is ${toString config.idr.kafka.port}.";
          }
        ];
      }
      (lib.optionalAttrs isKafka (lib.mkIf selected {
        idr.kafka = {
          clients.${client.id}.psk = declared.psk;
          inherit (declared) topics;
          acls = lib.mapAttrs' (label: lib.nameValuePair "${client.id}/${label}") declared.acls;
        };
      }))
    ];
  };
in {
  _class = "service";
  key = toString ./client.nix;
  imports = [top.self.modules.service.mesh];

  options.idr.kafkaClients = mkOption {
    type = types.attrsOf (types.submodule ({
      name,
      config,
      ...
    }: {
      options = {
        psk = mkOption {
          type = top.idr-lib.types.secretSource;
          description = "Source of the mesh PSK shared by this service and the brokers. Both machines read it.";
        };
        port = mkOption {
          type = types.port;
          default = 9092;
          description = "The brokers' port, their `idr.kafka.port`.";
        };
        topics = mkOption {
          type = types.attrsOf kafkaTypes.topic;
          default = {};
          description = "Topics that this service needs, which the brokers create and keep as declared, as their `idr.kafka.topics`.";
        };
        acls = mkOption {
          type = types.attrsOf (kafkaTypes.acl [{principal = lib.mkDefault "User:${client.id}";}]);
          default = {};
          description = "ACL bindings that this service needs, by labels of your choice, as the brokers' `idr.kafka.acls`. The principal is this service's own by default.";
        };
        bootstrapServers = mkOption {
          type = types.str;
          readOnly = true;
          default = "${name}.mesh:${toString config.port}";
          defaultText = lib.literalExpression ''"<id>.mesh:''${toString port}"'';
          description = "Bootstrap address of the brokers, for this service's Kafka settings.";
        };
        module = mkOption {
          type = types.deferredModule;
          readOnly = true;
          description = "Module that the brokers' service imports: it declares this service as their client, with the PSK, the topics and the ACL bindings.";
        };
      };
      config.module = brokersModule name config;
    }));
    default = {};
    description = "The Kafka services that this service uses, by the mesh ID of their brokers.";
  };

  config.idr.mesh.peers = lib.mapAttrs (_: declared: {inherit (declared) psk;}) config.idr.kafkaClients;
}
