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
  options.idr.temporal-client = mkOption {
    default = {};
    description = "Temporal connections supplied by the imported client modules.";
    type = types.attrsOf (types.submodule {
      options = {
        host = output types.str "Mesh name of the ready Temporal frontends, or localhost for a local connection.";
        port = output types.port "Temporal frontend gRPC port.";
        address = output types.str "Temporal frontend address in host:port form.";
        namespace = mkOption {
          type = types.nonEmptyStr;
          defaultText = lib.literalMD "The namespace selected by the frontend's client declaration.";
          description = "Temporal namespace to use by default in the application.";
        };
        tokenFile = mkOption {
          type = types.nullOr top.idr-lib.types.secret;
          default = null;
          description = ''
            Optional bearer token readable by the application's main unit.
            Read the file for each request to pick up renewed OIDC tokens.
          '';
        };
      };
    });
  };
}
