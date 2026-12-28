{
  top,
  lower,
}: {
  config,
  lib,
  ...
}: let
  inherit (lib) mkOption types;
  cfg = config.idr.nats;
  settings = lower (lib.filterAttrs (_: value: value != null) cfg.settings);
  mesh = config.idr.mesh;
  unit = config.systemd.unitName;
  clients = lib.attrValues cfg.clients;
  peers = lib.filter (c: c.meshId != null && c.psk != null) clients;
  logins = lib.filter (c: c.users != {}) clients;
  fixed = lib.filter (c: c.rotation == null) logins;
  rotation = c: let
    owner = lib.head c.rotation.names;
  in
    assert lib.assertMsg (lib.attrNames c.users == [owner]) "For NATS login rotation on ${unit}, declare only users.${owner}, the first name in rotation.names.";
      top.idr-lib.rotatingLogin c.rotation c.users.${owner}.password;
  global = lib.filter (c: c.account == null) logins;
  scoped = lib.groupBy (c: c.account) (lib.filter (c: c.account != null) logins);
  accounts =
    if lib.isList (settings.accounts or null) && lib.allUnique settings.accounts
    then lib.genAttrs settings.accounts (_: {})
    else settings.accounts or {};

  subjects = types.either types.nonEmptyStr (types.listOf types.nonEmptyStr);
  permission = action:
    mkOption {
      type = types.either subjects (types.attrsOf subjects);
      default = [];
      description = "Subjects this user may ${action}, or NATS allow and deny lists. An empty list denies all.";
    };
  # NATS treats a missing or empty subject list as unrestricted.
  direction = raw: let
    value =
      if lib.isAttrs raw
      then lower raw
      else raw;
  in
    if value == [] || value == {} || value == {deny = [];} || (value.allow or null) == []
    then {deny = [">"];}
    else value;
  login = user: entry: {
    inherit user;
    inherit (entry) password;
    permissions = {
      publish = direction entry.permissions.publish;
      subscribe = direction entry.permissions.subscribe;
      inherit (entry.permissions) allow_responses;
    };
  };
  serverUsers = client:
    if client.rotation == null
    then lib.mapAttrsToList login client.users
    else let
      r = rotation client;
      entry = client.users.${lib.head client.rotation.names};
    in [
      (login r.user entry)
      (login r.nextUser (entry // {password = r.next;}))
      ((login r.previousUser (entry // {password = r.previous;})) // {"@idr-expires@" = r.expires;})
    ];
  append = scope: members: let
    original = lower scope;
  in
    original
    // {
      users = (original.users or []) ++ lib.concatMap serverUsers members;
    };
in {
  _class = "service";
  key = toString ./clients.nix;
  imports = [
    (lib.modules.importApply ./client-options.nix top)
    (top.idr-lib.blockSecretRotation "NATS on ${unit} accepts one password per login. Configure client rotation or coordinate a manual change."
      (lib.concatMap (c: lib.mapAttrsToList (_: u: u.password) c.users) fixed))
  ];

  options.idr.nats = {
    clientsSettings = mkOption {
      type = types.raw;
      internal = true;
      readOnly = true;
      description = "Server settings with the client logins appended to the configured user lists.";
    };
    clients = mkOption {
      default = {};
      description = "Applications that may connect. Omit users for a client that supplies its own credentials.";
      type = types.attrsOf (types.submodule ({name, ...}: let
        client = cfg.clients.${name};
        names = lib.attrNames client.users;
      in {
        options = {
          meshId = mkOption {
            type = types.nullOr (types.strMatching "[0-9a-f]{12}");
            default = null;
            description = "Application mesh ID. Omit it and psk for clients in the server's own network namespace.";
          };
          psk = mkOption {
            type = types.nullOr top.idr-lib.types.secret;
            default = null;
            description = "WireGuard preshared key shared with the application.";
          };
          account = mkOption {
            type = types.nullOr types.nonEmptyStr;
            default = null;
            description = "Account in settings.accounts for these logins. Null appends them to settings.authorization.users.";
          };
          rotation = top.idr-lib.loginRotationOption;
          users = mkOption {
            default = {};
            description = "NATS users by login name. With rotation, declare only the first reserved login. Its permissions apply to all three.";
            type = types.attrsOf (types.submodule {
              options = {
                password = mkOption {
                  type = top.idr-lib.types.secret;
                  description = "Password shared between the broker and application.";
                };
                permissions = {
                  publish = permission "publish to";
                  subscribe = permission "subscribe to";
                  allow_responses = mkOption {
                    type = types.either types.bool (types.attrsOf (types.either types.str types.int));
                    default = false;
                    description = "Permit replies to requests, optionally with NATS response limits.";
                  };
                };
              };
            });
          };
          activeUser = mkOption {
            type = types.nullOr types.nonEmptyStr;
            default = null;
            apply = selected:
              if client.rotation != null
              then
                if selected == null
                then (rotation client).user
                else throw "NATS client ${name}: omit activeUser when rotation selects the login."
              else if selected != null
              then selected
              else if lib.length names == 1
              then lib.head names
              else null;
            defaultText = lib.literalMD "The current generated login, the sole login name, or null.";
            description = "Login supplied to the application. Select one for manual rotation, or let rotation select the active login.";
          };
          module = mkOption {
            type = types.deferredModule;
            readOnly = true;
            description = "Module for the application that provides idr.nats-client.<name>, the mesh peer when configured and the selected credentials.";
          };
        };
        config.module = lib.modules.importApply ./client.nix {
          inherit top name;
          inherit (client) meshId activeUser;
          rotating = client.rotation != null;
          password =
            if client.rotation != null
            then (rotation client).current
            else if client.activeUser == null
            then null
            else client.users.${client.activeUser}.password;
          server = {
            inherit unit;
            inherit (mesh) id;
            inherit (config.idr.network) namespace;
            inherit (cfg) port;
            peer = mesh.peers.${client.meshId}.module or (throw "Enable the mesh and set idr.nats.clients.${name}.psk on ${unit}.");
          };
        };
      }));
    };
  };

  config = {
    assertions = [
      {
        assertion = lib.all (c: (c.meshId == null) == (c.psk == null)) clients;
        message = "Set meshId and psk together for each mesh client of NATS service ${unit}.";
      }
      {
        assertion = peers == [] || (mesh.enable && lib.all (c: c.meshId != mesh.id) peers);
        message = "NATS service ${unit} needs an enabled mesh ID distinct from its mesh clients.";
      }
      {
        assertion = lib.all (c:
          if c.rotation != null
          then c.activeUser == (rotation c).user
          else if c.activeUser == null
          then c.users == {}
          else c.users ? ${c.activeUser})
        clients;
        message = "Select one of the declared NATS logins with activeUser for each client of ${unit} with users.";
      }
      {
        assertion = lib.all (name: lib.isAttrs (accounts.${name} or null)) (lib.attrNames scoped);
        message = "Declare the accounts of NATS ${unit}'s client logins in idr.nats.settings.accounts.";
      }
    ];
    idr.nats.clientsSettings =
      settings
      // lib.optionalAttrs (global != []) {authorization = append (settings.authorization or {}) global;}
      // lib.optionalAttrs (scoped != {} && lib.isAttrs accounts) {
        accounts = lib.mapAttrs (name: account:
          if scoped ? ${name}
          then append account scoped.${name}
          else account)
        accounts;
      };
    idr.secrets-used = map (c: c.psk) peers;
    idr.mesh.peers = lib.mkIf mesh.enable (lib.mkMerge (map (c: {
        ${c.meshId} = {
          inherit (c) psk;
          inbound.nats = {
            proto = "tcp";
            inherit (cfg) port;
          };
        };
      })
      peers));
  };
}
