# The README's RabbitMQ configurations, for the checks: `secret key` is a
# source in the checks' SOPS file, where the README has a file of its own.
{
  secret,
  ordersId,
}: {
  # A broker for the orders application: nix/role/rabbitmq.
  broker = {
    # ANCHOR: broker
    idr.rabbitmq = {
      cookie = secret "cookie";
      clients.orders = {
        meshId = ordersId;
        psk = secret "orders-psk";
        password = secret "orders-password";
        permissions.orders = {
          configure = "^orders\\.";
          write = ".*";
          read = "^orders\\.";
        };
      };
      definitions.queues = [
        {
          vhost = "orders";
          name = "orders.jobs";
          durable = true;
          arguments."x-queue-type" = "quorum";
        }
      ];
    };
    # ANCHOR_END: broker
  };

  # The orders application, which reads the URL from its credentials:
  # nix/role/orders.
  application = {config, ...}: let
    amqp = config.idr.rabbitmq-client.orders;
  in {
    # ANCHOR: application
    # The password is hexadecimal, so the URL needs no escaping.
    idr.secrets.amqp-url = {
      secrets.PASSWORD = amqp.password;
      template = "amqp://${amqp.user}:$PASSWORD@${amqp.host}:${toString amqp.port}/orders";
    };
    idr.secrets-restarts = [config.idr.secrets.amqp-url.restartTarget];
    systemd.service.serviceConfig = {
      DynamicUser = true;
      LoadCredential = "amqp-url:${config.idr.secrets.amqp-url.path}";
    };
    # ANCHOR_END: application
  };

  # A cluster of three members, beside the broker's settings.
  cluster = meshId: {
    # ANCHOR: cluster
    idr.mesh.peers.${meshId}.psk = secret "members-psk";
    idr.rabbitmq.cluster.enable = true;
    idr.rabbitmq.settings.default_queue_type = "quorum";
    # ANCHOR_END: cluster
  };

  # Topology, policies and parameters, with a shovel to the archive broker.
  declarations = archiveId: {config, ...}: {
    # ANCHOR: declarations
    idr.mesh.peers.${archiveId}.psk = secret "archive-psk";
    idr.secrets.archive-uri = {
      secrets.PASSWORD = secret "archive-password";
      # The password is hexadecimal, so the URI needs no escaping.
      template = "amqp://orders:$PASSWORD@${archiveId}.mesh/archive";
    };
    idr.rabbitmq = {
      plugins = ["rabbitmq_shovel"];
      definitions = {
        exchanges = [
          {
            vhost = "orders";
            name = "orders.events";
            type = "topic";
            durable = true;
          }
        ];
        queues = [
          {
            vhost = "orders";
            name = "orders.audit";
            durable = true;
            arguments."x-queue-type" = "quorum";
          }
        ];
        bindings = [
          {
            vhost = "orders";
            _id = "audit";
            source = "orders.events";
            destination = "orders.audit";
            destination_type = "queue";
            routing_key = "#";
          }
        ];
        policies = [
          {
            vhost = "orders";
            name = "jobs";
            pattern = "^orders\\.jobs$";
            apply-to = "queues";
            definition.delivery-limit = 5;
          }
        ];
        parameters = [
          {
            vhost = "orders";
            component = "shovel";
            name = "to-archive";
            value = {
              src-uri = "amqp:///orders";
              src-queue = "orders.audit";
              dest-uri = config.idr.secrets.archive-uri;
              dest-queue = "audit";
            };
          }
          {
            vhost = "orders";
            component = "operator_policy";
            name = "limits";
            value = {
              pattern = ".*";
              apply-to = "queues";
              priority = 0;
              definition.max-length-bytes = 1073741824;
            };
          }
        ];
      };
    };
    # ANCHOR_END: declarations
  };

  # AMQP over TLS, with a certificate of the mesh.
  tls = meshId: {
    # ANCHOR: tls
    idr.mesh.tls = {
      caSecret = secret "ca";
      certificates.amqp.names = ["${meshId}.mesh"];
    };
    idr.rabbitmq.settings = {
      "listeners.ssl.default" = 5671;
      "ssl_options.certfile" = "/run/idr-mesh/tls/amqp.pem";
      "ssl_options.keyfile" = "/run/idr-mesh/tls/amqp.key";
    };
    # ANCHOR_END: tls
  };
}
