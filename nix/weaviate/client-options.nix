top: {lib, ...}: let
  inherit (lib) mkOption types;
  output = type: description:
    mkOption {
      inherit type description;
      readOnly = true;
    };
in {
  _class = "service";
  key = toString ./client-options.nix;

  options.idr.weaviate-client = mkOption {
    type = types.attrsOf (types.submodule {
      options = {
        host = output types.str "Mesh name of the ready Weaviate members, or localhost for a local client.";
        port = output types.port "Weaviate HTTP port.";
        grpcPort = output types.port "Weaviate gRPC port.";
        apiKey = output top.idr-lib.types.secret "Active API key as a secret readable by the client's main unit.";
        onChange = mkOption {
          type = types.enum ["restart" "reload" "none"];
          default = "restart";
          description = "How the application picks up a new API key. Use reload if it rereads the file on reload, or none if it reads the file for each request.";
        };
      };
    });
    default = {};
    description = "Weaviate connections by client name.";
  };
}
