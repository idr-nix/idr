# The types of declared topics and ACL bindings, in Kafka's own terms, which
# the brokers and their clients share.
{lib}: let
  inherit (lib) mkOption types;
  scalar = types.oneOf [types.str types.int types.bool types.float];
in {
  topic = types.submodule {
    options = {
      partitions = mkOption {
        type = types.ints.positive;
        description = "Number of partitions. Kafka adds partitions but never removes them.";
      };
      replicationFactor = mkOption {
        type = types.nullOr types.ints.positive;
        default = null;
        description = "Number of replicas of each partition; null for the brokers' `default.replication.factor`. Kafka keeps it when the topic exists: changing it takes a reassignment, which is the operator's.";
      };
      config = mkOption {
        type = types.attrsOf (types.nullOr (types.either scalar (types.listOf scalar)));
        default = {};
        example = {
          "retention.ms" = 86400000;
          "cleanup.policy" = ["compact" "delete"];
        };
        description = "The topic's configuration, with Kafka's topic-level keys, such as `retention.ms`. Lists become comma-separated values, and null values are omitted. Keys that the topic overrides and this omits go back to the brokers' defaults, except the throttle of a reassignment (`leader.replication.throttled.replicas` and `follower.replication.throttled.replicas`).";
      };
    };
  };

  # Its modules can set a default principal.
  acl = modules:
    types.submoduleWith {
      modules =
        [
          {
            options = {
              principal = mkOption {
                type = types.strMatching "User:([0-9a-f]{12}|[*])";
                example = "User:7e3900000001";
                description = "The principal, `User:` and the mesh ID of the service that connects, or `User:*` for every service.";
              };
              resource = {
                type = mkOption {
                  type = types.enum ["TOPIC" "GROUP" "CLUSTER" "TRANSACTIONAL_ID" "DELEGATION_TOKEN" "USER"];
                  description = "Kafka's resource type.";
                };
                name = mkOption {
                  type = types.nonEmptyStr;
                  example = "orders";
                  description = "The resource's name, `*` for all of its type, or its beginning with `patternType = \"PREFIXED\"`. The cluster is `kafka-cluster`.";
                };
                patternType = mkOption {
                  type = types.enum ["LITERAL" "PREFIXED"];
                  default = "LITERAL";
                  description = "How `name` matches.";
                };
              };
              operations = mkOption {
                type = types.nonEmptyListOf (types.enum ["ALL" "READ" "WRITE" "CREATE" "DELETE" "ALTER" "DESCRIBE" "CLUSTER_ACTION" "DESCRIBE_CONFIGS" "ALTER_CONFIGS" "IDEMPOTENT_WRITE" "CREATE_TOKENS" "DESCRIBE_TOKENS" "TWO_PHASE_COMMIT"]);
                example = ["READ" "DESCRIBE"];
                description = "Kafka's operations, one ACL binding each.";
              };
              permission = mkOption {
                type = types.enum ["ALLOW" "DENY"];
                default = "ALLOW";
                description = "Whether the binding allows or denies the operations.";
              };
              host = mkOption {
                type = types.nonEmptyStr;
                default = "*";
                description = "The address that the binding applies to, or `*` for every address.";
              };
            };
          }
        ]
        ++ modules;
    };
}
