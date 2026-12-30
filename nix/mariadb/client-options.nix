top: {lib, ...}: let
  inherit (lib) types mkOption;
  read = type: description:
    mkOption {
      inherit type description;
      readOnly = true;
    };
in {
  _class = "service";
  key = toString ./client-options.nix;
  options.idr.mariadb-client = mkOption {
    default = {};
    description = "MariaDB connections supplied by the imported client modules.";
    type = types.attrsOf (types.submodule {
      options = {
        host = read types.str "Mesh name of the ready servers, or the local address.";
        port = read types.port "MariaDB port.";
        galera = read types.bool "Whether the server belongs to a Galera cluster.";
        user = read types.str "Active login.";
        password = read top.idr-lib.types.secret "Password of the active login, for settings that take a secret.";
        passwordFile = read types.str "Runtime path of the password file for the active login.";
        credentials = read (types.nullOr top.idr-lib.types.secret) "With onChange = reload, the runtime JSON file containing user and password together.";
        databases = read (types.listOf types.str) "Databases declared for this client.";
        onChange = mkOption {
          type = types.enum ["restart" "reload"];
          default = "restart";
          description = "How the application applies a changed login. Reload requires a service that rereads both the user and password from credentials.";
        };
      };
    });
  };
}
