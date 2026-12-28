{lib, ...}: let
  inherit (lib) mkOption types;
in {
  _class = "service";

  options.idr.rspamd-client = mkOption {
    type = types.attrsOf (types.submodule ({config, ...}: {
      options = {
        host = mkOption {
          type = types.str;
          readOnly = true;
          description = "Mesh name of the ready Rspamd members, or localhost for a local client.";
        };
        port = mkOption {
          type = types.port;
          readOnly = true;
          description = "Rspamd scan port.";
        };
        url = mkOption {
          type = types.str;
          readOnly = true;
          default = "http://${config.host}:${toString config.port}/checkv2";
          defaultText = lib.literalMD "`http://<host>:<port>/checkv2`";
          description = "URL that takes a raw message in a POST request and returns Rspamd's verdict as JSON.";
        };
      };
    }));
    default = {};
    description = "Rspamd connections by client name.";
  };
}
