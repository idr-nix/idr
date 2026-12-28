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
