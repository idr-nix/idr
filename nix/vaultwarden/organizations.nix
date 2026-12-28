top: {
  config,
  lib,
  ...
}: let
  inherit (lib) mkOption types;
  inherit (top.idr-lib) team;
  cfg = config.idr.vaultwarden;
  unit = config.systemd.unitName;
  uuid = types.strMatching "[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}";
  staff = lib.filterAttrs (_: person: !(person.system or false)) team;
  names = description:
    mkOption {
      type = types.listOf types.nonEmptyStr;
      default = [];
      inherit description;
    };
  principals = description:
    mkOption {
      type = types.submodule {
        options = {
          groups = names "Groups of the team input.";
          people = names "Names of people in the team input.";
        };
      };
      default = {};
      inherit description;
    };
  select = chosen: lib.attrNames (lib.filterAttrs (person: entry: lib.elem person chosen.people || lib.any (group: lib.elem group (entry.groups or [])) chosen.groups) staff);
  addressOf = organization: person: organization.addresses.${person} or (staff.${person}.mail or "");
  # By person, where the greatest permission wins.
  permissions = collection:
    lib.genAttrs (select collection.readers) (_: "read")
    // lib.genAttrs (select collection.editors) (_: "edit")
    // lib.genAttrs (select collection.managers) (_: "manage");
  target = name: organization: let
    granted = lib.mapAttrs (_: permissions) organization.collections;
  in {
    inherit name;
    inherit (organization) id confirm;
    inherit (cfg.server) verifiesAddresses;
    credential = "organization-${name}";
    collections = lib.mapAttrs (_: collection: {inherit (collection) id name;}) organization.collections;
    members =
      map (person: {
        name = person;
        email = addressOf organization person;
        grants = lib.concatMapAttrs (key: people: lib.optionalAttrs (people ? ${person}) {${key} = people.${person};}) granted;
      }) (select organization.members)
      ++ lib.mapAttrsToList (account: entry: {
        name = account;
        inherit (entry) email;
        grants = lib.mapAttrs (_: _: "edit") (lib.filterAttrs (_: collection: lib.elem account collection.publishers) organization.collections);
      })
      organization.accounts;
  };
  check = name: organization: let
    option = "idr.vaultwarden.organizations.${name}";
    chosen = select organization.members;
    collections = lib.attrValues organization.collections;
    created = lib.filter (collection: collection.id == null) collections;
    adopted = lib.filter (id: id != null) (map (collection: collection.id) collections);
    named = [organization.members] ++ lib.concatMap (collection: [collection.readers collection.editors collection.managers]) collections;
    unknown = lib.filter (person: !(staff ? ${person})) (lib.unique (lib.concatMap (chosen: chosen.people) named ++ lib.attrNames organization.addresses));
    unreachable = lib.filter (person: addressOf organization person == "") chosen;
    addresses = map (member: lib.toLower member.email) (target name organization).members;
    unlisted = lib.subtractLists (lib.attrNames organization.accounts) (lib.concatMap (collection: collection.publishers) collections);
    list = lib.concatStringsSep ", ";
  in [
    {
      # An empty team input would otherwise revoke everybody.
      assertion = chosen != [];
      message = "${option}.members on ${unit} selects nobody of the team input.";
    }
    {
      assertion = unknown == [];
      message = "${option} on ${unit} names people who are not in the team input: ${list unknown}.";
    }
    {
      assertion = unreachable == [];
      message = "${option} on ${unit} needs a mail address in the team input for: ${list unreachable}.";
    }
    {
      assertion = lib.allUnique addresses;
      message = "${option} on ${unit} gives several members one address.";
    }
    {
      assertion = unlisted == [];
      message = "Declare these publishers in ${option}.accounts on ${unit}: ${list unlisted}.";
    }
    {
      assertion = lib.allUnique adopted && lib.allUnique (map (collection: collection.name) created) && lib.all (key: builtins.match "[a-zA-Z0-9_.-]+" key != null) (lib.attrNames organization.collections);
      message = "Give the collections of ${option} on ${unit} distinct IDs or names, and keys of letters, digits, dots, dashes and underscores.";
    }
  ];
  own = ''source=${builtins.toJSON unit},endpoint="files"'';
  metric = "idr_vaultwarden_organizations";
in {
  _class = "service";
  key = toString ./organizations.nix;
  imports = [
    (lib.modules.importApply ./client-unit.nix top)
    (top.idr-lib.blockSecretRotation "Vaultwarden keeps one API key for an organization. Rotate it in the web vault, then deploy the new one."
      (map (organization: organization.apiKey) (lib.attrValues cfg.organizations)))
  ];

  options.idr.vaultwarden.organizations = mkOption {
    default = {};
    description = ''
      Existing organizations whose members and access come from the team
      input. The account is an Admin in each. People who leave the
      declaration lose their membership's access, and nothing in the vault
      is ever deleted.
    '';
    type = types.attrsOf (types.submodule ({config, ...}: let
      organization = config;
    in {
      options = {
        id = mkOption {
          type = uuid;
          description = "ID of the organization.";
        };
        apiKey = mkOption {
          type = top.idr-lib.types.secret;
          description = "The `client_secret` of the organization's API key, which invites and revokes members.";
        };
        confirm = mkOption {
          type = types.bool;
          default = true;
          description = ''
            Confirm people who have accepted their invitation. This takes
            effect only if the server verifies addresses. Otherwise an Owner
            confirms each member in the web vault.
          '';
        };
        members = principals "People who belong to the organization.";
        addresses = mkOption {
          type = types.attrsOf types.nonEmptyStr;
          default = {};
          example = {John = "john.doe@example.com";};
          description = "Vault addresses by the names of the team input, where they differ from `mail`.";
        };
        accounts = mkOption {
          type = types.attrsOf (types.submodule {
            options.email = mkOption {
              type = types.nonEmptyStr;
              description = "Address of the account.";
            };
          });
          default = {};
          description = "Service accounts to admit beside the people, such as those that publish logins.";
        };
        collections = mkOption {
          default = {};
          description = "Collections by local name. A collection that is no longer declared stays as it is.";
          type = types.attrsOf (types.submodule ({
            config,
            name,
            ...
          }: {
            options = {
              id = mkOption {
                type = types.nullOr uuid;
                default = null;
                description = "ID of an existing collection to manage. Null creates one.";
              };
              name = mkOption {
                type = types.nonEmptyStr;
                default = name;
                description = "Name to create the collection with. Rename it in the web vault afterwards.";
              };
              readers = principals "Members who can read the items.";
              editors = principals "Members who can also change the items.";
              managers = principals "Members with Bitwarden's manage permission. Who has access still follows this declaration.";
              publishers = names "Names in `accounts` that can change the items.";
              reference = mkOption {
                type = types.attrs;
                readOnly = true;
                default = {
                  organizationId = organization.id;
                  inherit (config) id;
                  externalId =
                    if config.id == null
                    then "idr:${name}"
                    else null;
                };
                defaultText = lib.literalMD "The organization with the collection's ID or its external ID.";
                description = "The collection, for the `collection` of a publication.";
              };
            };
          }));
        };
      };
    }));
  };

  config = {
    assertions =
      lib.concatLists (lib.mapAttrsToList check cfg.organizations)
      ++ [
        {
          assertion = lib.allUnique (map (organization: organization.id) (lib.attrValues cfg.organizations));
          message = "Declare each organization of idr.vaultwarden.organizations on ${unit} once.";
        }
      ];
    idr.vaultwarden.reconciler = {
      command = "organizations";
      targets = lib.mapAttrsToList target cfg.organizations;
      secrets = lib.mapAttrs' (name: organization: lib.nameValuePair "organization-${name}" organization.apiKey) cfg.organizations;
    };
    idr.telemetry.alerts.idr-vaultwarden-organizations.rules = lib.mkIf config.idr.telemetry.collecting (lib.mapAttrsRecursive (_: lib.mkDefault) {
      IdrVaultwardenOrganizationFailed = {
        expr = "${metric}_failed{${own}} == 1";
        for = "15m";
        annotations.summary = "The Vaultwarden organization {{ $labels.name }} does not follow its declaration. People who left can still have access.";
      };
      IdrVaultwardenOwnerLeft = {
        expr = ''${metric}_members{${own},state="owner_left"} > 0'';
        annotations.summary = "{{ $value }} Owners of the Vaultwarden organization {{ $labels.name }} are no longer declared. Another Owner has to remove them.";
      };
      IdrVaultwardenMembersWaiting = {
        expr = ''${metric}_members{${own},state=~"waiting|conflict"} > 0'';
        for = "1d";
        annotations.summary = "{{ $value }} members of the Vaultwarden organization {{ $labels.name }} wait for an Owner ({{ $labels.state }}).";
      };
    });
  };
}
