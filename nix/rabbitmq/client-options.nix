# What a service learns of the RabbitMQ brokers that it connects to.
top: {lib, ...}: let
  inherit (lib) mkOption types;
in {
  _class = "service";
  key = toString ./client-options.nix;

  options.idr.rabbitmq-client = mkOption {
    type = types.attrsOf (types.submodule {
      options = {
        host = mkOption {
          type = types.str;
          readOnly = true;
          description = "The broker's mesh name, which resolves to its ready members, or localhost for a client in the broker's own namespace.";
        };
        port = mkOption {
          type = types.nullOr types.port;
          readOnly = true;
          description = "The broker's AMQP port, or null when it has no plain listener.";
        };
        tlsPort = mkOption {
          type = types.nullOr types.port;
          readOnly = true;
          description = "The broker's AMQPS port, or null when it has no TLS listener.";
        };
        user = mkOption {
          type = types.str;
          readOnly = true;
          description = "The client's user.";
        };
        onChange = mkOption {
          type = types.enum ["restart" "reload"];
          default = "restart";
          description = "Action when the selected RabbitMQ login or password changes. A reloading application reads credentials again.";
        };
        credentials = mkOption {
          type = types.nullOr top.idr-lib.types.secret;
          readOnly = true;
          description = "Runtime JSON file with user and password for reload mode, null for restart mode.";
        };
        password = mkOption {
          type = top.idr-lib.types.secret;
          readOnly = true;
          description = "The secret with the user's password, which the service's main unit reads.";
        };
      };
    });
    default = {};
    description = "The RabbitMQ brokers that the service connects to, by the names of its clients in them.";
  };
}
