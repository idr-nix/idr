{
  top,
  json,
}: {
  config,
  lib,
  ...
}: let
  inherit (lib) mkOption types;
  cfg = config.idr.dex;
  unit = config.systemd.unitName;
in {
  _class = "service";
  key = toString ./clients.nix;

  options.idr.dex.clients = mkOption {
    default = {};
    description = ''
      Applications that sign people in through Dex, with a secret that both
      sides receive. Give public clients in settings.staticClients.
    '';
    type = types.attrsOf (types.submodule ({
      name,
      config,
      ...
    }: let
      rotating = config.rotation != null;
      rotation = top.idr-lib.rotatingLogin config.rotation config.secret;
    in {
      options = {
        id = mkOption {
          type = types.nonEmptyStr;
          default = name;
          defaultText = lib.literalMD "the client's name";
          description = "Client ID. With rotation, the IDs come from rotation.names instead.";
        };
        secret = mkOption {
          type = top.idr-lib.types.secret;
          description = "Client secret shared between Dex and the application.";
        };
        rotation = top.idr-lib.loginRotationOption;
        settings = mkOption {
          type = types.lazyAttrsOf json;
          default = {};
          example = {redirectURIs = ["https://grafana.example.com/login/generic_oauth"];};
          description = "Other fields of the client in Dex's staticClients, such as redirectURIs, trustedPeers and allowedConnectors. The name defaults to that of this entry.";
        };
        activeId = mkOption {
          type = types.str;
          readOnly = true;
          default =
            if rotating
            then rotation.user
            else config.id;
          defaultText = lib.literalMD "the client ID, which promotion selects with rotation";
          description = "Client ID supplied to the application.";
        };
        ids = mkOption {
          type = types.listOf types.str;
          readOnly = true;
          default = lib.attrNames config.secrets;
          defaultText = lib.literalMD "the client ID, or the three of rotation.names";
          description = "Every client ID that Dex accepts for this application, for another client's trustedPeers or ssoSharedWith.";
        };
        secrets = mkOption {
          type = types.attrsOf types.raw;
          internal = true;
          readOnly = true;
          default =
            if rotating
            then rotation.passwords
            else {${config.id} = config.secret;};
          description = "The secret of each client ID.";
        };
        module = mkOption {
          type = types.deferredModule;
          readOnly = true;
          description = "Import into the application to receive the issuer, client ID and secret in idr.dex-client.<name>.";
        };
      };
      config.module = lib.modules.importApply ./client.nix {
        inherit top name;
        inherit (cfg.settings) issuer;
        client = config;
      };
    }));
  };

  config = {
    assertions = [
      {
        assertion = lib.all (client: !(client.settings ? id || client.settings ? secret)) (lib.attrValues cfg.clients);
        message = "Set the ID and secret of Dex ${unit}'s clients in idr.dex.clients.<name>.id and secret, not in their settings.";
      }
      {
        assertion = lib.all (name: let
          client = cfg.clients.${name};
        in
          client.rotation == null || lib.elem client.id [name (lib.head client.rotation.names)]) (lib.attrNames cfg.clients);
        message = "Client rotation on Dex ${unit} takes the client IDs from rotation.names. Omit id.";
      }
    ];
    idr.dex.settings.staticClients = lib.mkIf (cfg.clients != {}) (lib.concatLists (lib.mapAttrsToList (name: client:
      lib.mapAttrsToList (id: secret: {inherit name;} // client.settings // {inherit id secret;}) client.secrets)
    cfg.clients));
  };
}
