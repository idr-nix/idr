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
  options.idr.mongodb-client = mkOption {
    default = {};
    description = "MongoDB connections supplied by the imported client modules.";
    type = types.attrsOf (types.submodule {
      options = {
        host = read types.str "SRV seed name of the servers or routers, or the local address.";
        database = read types.str "Application database.";
        user = read types.str "Active login.";
        password = read top.idr-lib.types.secret "Password file for the active login.";
        credentials = read (types.nullOr top.idr-lib.types.secret) "With onChange = reload, the runtime JSON file containing user and password together.";
        replicaSet = read (types.nullOr types.str) "Replica set name, absent for routers and standalone servers.";
        url = read types.str "Driver URL without credentials. Supply user and password separately.";
        onChange = mkOption {
          type = types.enum ["restart" "reload"];
          default = "restart";
          description = "How the application applies a changed login. Reload requires a service that rereads both the username and password.";
        };
        options = mkOption {
          type = types.attrsOf (types.oneOf [types.str types.int types.bool]);
          default = {};
          description = "MongoDB URI options, including driver pool limits.";
        };
      };
    });
  };
}
