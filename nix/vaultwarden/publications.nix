top: {
  config,
  lib,
  ...
}: let
  inherit (lib) mkOption types;
  cfg = config.idr.vaultwarden;
  unit = config.systemd.unitName;
  uuid = types.strMatching "[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}";
  optional = type: description:
    mkOption {
      type = types.nullOr type;
      default = null;
      inherit description;
    };
  # In the order of Bitwarden's numbers.
  matches = ["domain" "host" "startsWith" "exact" "regularExpression" "never"];
  target = name: publication: let
    inherit (publication) collection login;
  in {
    inherit name;
    organization = collection.organizationId;
    collection = collection.id;
    external = collection.externalId;
    item = publication.itemId;
    label = login.name;
    inherit (login) username;
    password = "password-${name}";
    totp =
      if login.totp == null
      then null
      else "totp-${name}";
    uris =
      lib.mapNullable (map (entry: {
        inherit (entry) uri;
        match = lib.mapNullable (strategy: lib.lists.findFirstIndex (known: known == strategy) null matches) entry.match;
      }))
      login.uris;
    inherit (publication) verify;
  };
  secrets = lib.concatMapAttrs (name: {login, ...}:
    {"password-${name}" = login.password;}
    // lib.optionalAttrs (login.totp != null) {"totp-${name}" = login.totp;})
  cfg.publications;
  # A prepared value is not accepted yet, and a previous one no longer.
  inUse = secret: let
    source = secret.source or {};
  in
    (source.previousOf or null) == null && !(source.generation.next or false) && !(source.rotationKey.next or false);
  items = lib.filter (id: id != null) (lib.mapAttrsToList (_: publication: publication.itemId) cfg.publications);
  own = ''source=${builtins.toJSON unit},endpoint="files"'';
in {
  _class = "service";
  key = toString ./publications.nix;
  imports = [(lib.modules.importApply ./client-unit.nix top)];

  options.idr.vaultwarden.publications = mkOption {
    default = {};
    description = ''
      Logins to show in a collection, by names that are unique there. The
      custom field `idr-publication` ties an item to its publication, so
      people can move on with its notes and other fields. An item stays when
      its publication is no longer declared.
    '';
    type = types.attrsOf (types.submodule ({name, ...}: {
      options = {
        collection = mkOption {
          description = "Collection of the item, as the `reference` of a declared collection or by its organization's and its own ID. The account can edit its items.";
          type = types.submodule {
            options = {
              organizationId = mkOption {
                type = uuid;
                description = "ID of the organization.";
              };
              id = optional uuid "ID of the collection.";
              externalId = optional types.nonEmptyStr "External ID of the collection, in place of its ID.";
            };
          };
        };
        itemId = optional uuid "ID of an existing item to take over. It is needed until the item has been published once.";
        login = {
          name = mkOption {
            type = types.nonEmptyStr;
            default = name;
            description = "Name of the item.";
          };
          username = optional types.str "User name. Null leaves the item's own.";
          password = mkOption {
            type = top.idr-lib.types.secret;
            description = "Password that the target accepts.";
          };
          totp = optional top.idr-lib.types.secret "Authenticator key. Null leaves the item's own.";
          uris = mkOption {
            type = types.nullOr (types.listOf (types.submodule {
              options = {
                uri = mkOption {
                  type = types.nonEmptyStr;
                  description = "Address of the login page or application.";
                };
                match = optional (types.enum matches) "How clients match the address. Null leaves it to the client.";
              };
            }));
            default = null;
            description = "All addresses of the item. Null leaves the item's own.";
          };
        };
        verify = optional (types.listOf types.str) ''
          Command that succeeds once the target accepts the login, given as
          LOGIN_USERNAME and in the file LOGIN_PASSWORD_FILE. A changed login
          is published only after it has succeeded. Its output is discarded.
        '';
      };
    }));
  };

  config = {
    assertions =
      lib.mapAttrsToList (name: publication: {
        assertion = (publication.collection.id == null) != (publication.collection.externalId == null);
        message = "Name the collection of idr.vaultwarden.publications.${name} on ${unit} by its ID or by its external ID.";
      })
      cfg.publications
      ++ lib.mapAttrsToList (name: secret: {
        assertion = inUse secret;
        message = "The credential ${name} of idr.vaultwarden.publications on ${unit} is a prepared or a previous value. Publish the secret that the target uses.";
      })
      secrets
      ++ lib.mapAttrsToList (name: publication: {
        assertion = publication.verify != [];
        message = "Give idr.vaultwarden.publications.${name}.verify on ${unit} a command, or null.";
      })
      cfg.publications
      ++ [
        {
          assertion = lib.allUnique items;
          message = "Two of idr.vaultwarden.publications on ${unit} have the same itemId.";
        }
      ];
    idr.vaultwarden.reconciler = {
      command = "publications";
      targets = lib.mapAttrsToList target cfg.publications;
      inherit secrets;
    };
    idr.telemetry.alerts.idr-vaultwarden-publications.rules = lib.mkIf config.idr.telemetry.collecting (lib.mapAttrsRecursive (_: lib.mkDefault) {
      IdrVaultwardenPublicationFailed = {
        expr = "idr_vaultwarden_publications_failed{${own}} == 1";
        for = "15m";
        annotations.summary = "The login {{ $labels.name }} could not be published to Vaultwarden. People can still see its previous password there.";
      };
    });
  };
}
