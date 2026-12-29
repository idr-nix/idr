# What an application's service learns of the Valkey services that it uses
# as a client.
top: {lib, ...}: let
  inherit (lib) mkOption types;
  readOnly = type: description:
    mkOption {
      inherit type description;
      readOnly = true;
    };
in {
  _class = "service";
  key = toString ./client-options.nix;

  options.idr.valkey-client = mkOption {
    type = types.attrsOf (types.submodule {
      options = {
        host = readOnly types.str "The Valkey service's mesh name, `<id>.mesh`, which resolves to its ready instances, or `localhost` in the same network namespace.";
        port = readOnly (types.nullOr types.port) "The plaintext port; null when the service has none.";
        tlsPort = readOnly (types.nullOr types.port) "The TLS port, when the service has one.";
        sentinel = readOnly (types.nullOr (types.submodule {
          options = {
            port = readOnly types.port "The Sentinels' port at `host`.";
            primaryName = readOnly types.str "The name under which the Sentinels know the primary.";
          };
        })) "With Sentinel, where the application asks for the primary; null otherwise.";
        cluster = readOnly types.bool "Whether the service is a Valkey Cluster, which the application reaches with a cluster client, from `host` and a port.";
        user = readOnly types.str "The user that the application logs in as.";
        password = readOnly (types.nullOr top.idr-lib.types.secret) "The user's first password, as a secret of the application's service, with `path` and `group`; null when the user has none.";
        primaryProxy = {
          enable = lib.mkEnableOption "a private proxy to the Valkey primary for clients that do not discover it themselves";
          socketPath = readOnly types.str "Unix socket shared by the primary proxy and the application's main unit when the proxy is enabled.";
          port = mkOption {
            type = types.nullOr types.port;
            default = null;
            example = 6379;
            description = "Also listen on 127.0.0.1 and ::1 in the application's private network namespace.";
          };
          localPassword = mkOption {
            type = types.nullOr top.idr-lib.types.secret;
            default = null;
            description = "Require the application to authenticate as default with this local password. By default the private socket and network namespace control access.";
          };
          maxConnections = mkOption {
            type = types.ints.positive;
            default = 256;
            description = "Maximum simultaneous client connections across the proxy's listeners.";
          };
        };
        onChange = mkOption {
          type = types.enum ["restart" "reload"];
          default = "restart";
          description = "How the main unit picks up a changed password. Reload requires an application that rereads the file at `password.path`.";
        };
      };
    });
    default = {};
    description = "The Valkey services that this service uses, by the names of its clients there, as `idr.valkey.clients.<name>.module` sets them.";
  };
}
