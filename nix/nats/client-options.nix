top: {lib, ...}: let
  inherit (lib) types;
  output = type: description:
    lib.mkOption {
      inherit type description;
      readOnly = true;
    };
in {
  _class = "service";
  key = toString ./client-options.nix;
  options.idr.nats-client = lib.mkOption {
    default = {};
    description = "NATS connections supplied by the imported client modules.";
    type = types.attrsOf (types.submodule {
      options = {
        host = output types.str "Mesh name of ready NATS servers, or localhost for a local connection.";
        port = output types.port "NATS client port.";
        user = output (types.nullOr types.str) "Active NATS login, or null when the application supplies its own credentials.";
        password = output (types.nullOr top.idr-lib.types.secret) "Active password, or null when the application supplies its own credentials.";
        onChange = lib.mkOption {
          type = types.enum ["restart" "reload"];
          default = "restart";
          description = "How the main unit picks up a changed login and password. Reload requires an application that rereads credentials.";
        };
        credentials = output (types.nullOr top.idr-lib.types.secret) "Runtime JSON file containing user and password in reload mode, otherwise null.";
      };
    });
  };
}
