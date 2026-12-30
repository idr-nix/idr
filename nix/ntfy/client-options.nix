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

  options.idr.ntfy-client = mkOption {
    type = types.attrsOf (types.submodule {
      options = {
        host = output types.str "The ready ntfy server's mesh name, or localhost in its own namespace.";
        port = output types.port "The ntfy HTTP port.";
        token = output (types.nullOr top.idr-lib.types.secret) "The selected bearer token including its prefix, or null for an application supplying its own credentials.";
        alertmanagerWebhook = output (types.functionTo (types.attrsOf types.raw)) ''
          Given a topic, return an Alertmanager webhook_configs entry for
          this client's token. Group alerts by alertname in the route.
          Each notification contains the group status and count, with
          machine names or instances and summaries clipped to fit Web Push.
        '';
        onChange = mkOption {
          type = types.enum ["restart" "reload" "none"];
          default = "restart";
          description = "How the application picks up a changed token. Use none when reading it for every request.";
        };
      };
    });
    default = {};
    description = "ntfy connections by client name.";
  };
}
