# Declares the applications' access. The provisioner applies `logins` and
# `databases` to the server.
top: {
  config,
  lib,
  ...
}: let
  inherit (lib) mkOption types;
  cfg = config.idr.mariadb;
  mesh = config.idr.mesh;
  unit = config.systemd.unitName;
  namespace = config.idr.network.namespace;
  clients = lib.attrValues cfg.clients;
  peers = lib.filter (c: c.meshId != null && c.psk != null) clients;
  loginNames = lib.concatMap (c: lib.attrNames c.logins) clients;
  databaseNames = lib.unique (lib.concatMap (c: lib.attrNames c.databases) clients);
  grants = lib.concatMap (c: lib.attrValues c.databases) clients;

  privileges = import ./provision/privileges.nix;
  reservedLogins = ["root" "mysql" "mariadb.sys" "public" (lib.toLower cfg.user)];
  # Access to the system schemas would let a client change its own grants.
  reservedDatabases = ["mysql" "sys" "information_schema" "performance_schema" "idr_provision"];
  # GRANT reads _ and % in a database name as wildcards. The grant tables hold
  # the escaped name in 64 characters.
  grantPattern = lib.replaceStrings ["\\" "_" "%"] ["\\\\" "\\_" "\\%"];
  # The grant tables ignore trailing spaces in a login.
  validLogin = login:
    lib.stringLength login
    <= 128
    && builtins.match "[^[:cntrl:]]*[^[:cntrl:] ]" login != null
    && !lib.elem (lib.toLower login) reservedLogins;
  validDatabase = database:
    lib.stringLength (grantPattern database)
    <= 64
    && builtins.match "[^[:cntrl:]]*[^[:cntrl:] ]" database != null
    && !lib.elem (lib.toLower database) reservedDatabases;
in {
  _class = "service";
  key = toString ./clients.nix;
  imports = [
    (lib.modules.importApply ./client-options.nix top)
    (top.idr-lib.blockSecretRotation "MariaDB on ${unit} accepts one password per login. Configure client rotation or coordinate a manual change."
      (map (c: c.password) (lib.filter (c: c.rotation == null) clients)))
  ];

  options.idr.mariadb.clients = mkOption {
    default = {};
    description = ''
      Applications that may connect. A client removed from the configuration
      loses its access. Its databases and their content stay.
    '';
    type = types.attrsOf (types.submodule ({
      name,
      config,
      ...
    }: let
      rotating = config.rotation != null;
      rotation = top.idr-lib.rotatingLogin config.rotation config.password;
    in {
      options = {
        meshId = mkOption {
          type = types.nullOr (types.strMatching "[0-9a-f]{12}");
          default = null;
          example = "a1a1a1a1a1a1";
          description = "Application mesh ID. Omit it and psk for an application in the server's own network namespace.";
        };
        psk = mkOption {
          type = types.nullOr top.idr-lib.types.secret;
          default = null;
          description = "WireGuard preshared key shared with the application. Clients with one meshId give the same key.";
        };
        user = mkOption {
          type = types.nonEmptyStr;
          default = name;
          defaultText = lib.literalMD "the client's name";
          description = "Login of the application. With rotation, the logins come from rotation.names instead.";
        };
        password = mkOption {
          type = top.idr-lib.types.secret;
          description = "Password shared between the server and the application. Reserved characters need no escaping.";
        };
        rotation = top.idr-lib.loginRotationOption;
        adopt = mkOption {
          type = types.bool;
          default = false;
          description = "Take over accounts with this client's login names that exist on the server but were not created by IDR. This replaces their passwords.";
        };
        databases = mkOption {
          default = {};
          description = "Databases that the client uses. A missing database is created. None is ever deleted.";
          type = types.attrsOf (types.submodule {
            options.privileges = mkOption {
              type = types.listOf (types.enum privileges);
              default = [];
              example = ["SELECT" "INSERT" "UPDATE" "DELETE"];
              description = "Privileges on every object in the database. An empty list grants nothing.";
            };
          });
        };
        activeUser = mkOption {
          type = types.str;
          readOnly = true;
          description = "Login supplied to the application. With rotation, promotion selects it.";
        };
        logins = mkOption {
          type = types.attrsOf types.raw;
          internal = true;
          readOnly = true;
          description = "Every login of this client, with its password and, for an outgoing login, the time in Unix seconds from which it is refused.";
        };
        module = mkOption {
          type = types.deferredModule;
          readOnly = true;
          description = "Import into the application to receive its connection in idr.mariadb-client.<name> and, with meshId and psk, mesh access.";
        };
      };
      config = {
        activeUser =
          if rotating
          then rotation.user
          else config.user;
        logins =
          if rotating
          then {
            ${rotation.user} = {
              password = rotation.current;
              expires = null;
            };
            ${rotation.nextUser} = {
              password = rotation.next;
              expires = null;
            };
            ${rotation.previousUser} = {
              password = rotation.previous;
              inherit (rotation) expires;
            };
          }
          else {
            ${config.user} = {
              inherit (config) password;
              expires = null;
            };
          };
        module = lib.modules.importApply ./client.nix {
          inherit top name;
          client = config;
          server = {
            inherit unit namespace;
            inherit (cfg) port;
            galera = cfg.galera.enable;
            inherit (mesh) id;
            peer = mesh.peers.${config.meshId}.module or (throw "Enable the mesh on ${unit} and set idr.mariadb.clients.${name}.psk for this mesh client.");
          };
        };
      };
    }));
  };

  config = {
    assertions = [
      {
        assertion = lib.all (c: (c.meshId == null) == (c.psk == null)) clients;
        message = "Set meshId and psk together for each mesh client of MariaDB ${unit}.";
      }
      {
        assertion = peers == [] || (mesh.enable && lib.all (c: c.meshId != mesh.id) peers);
        message = "MariaDB ${unit} needs an enabled mesh ID distinct from its mesh clients.";
      }
      {
        assertion = lib.all (name: let
          c = cfg.clients.${name};
        in
          c.rotation == null || lib.elem c.user [name (lib.head c.rotation.names)]) (lib.attrNames cfg.clients);
        message = "MariaDB client rotation on ${unit} takes its logins from rotation.names. Omit user, or put it first in names.";
      }
      {
        assertion = lib.allUnique loginNames;
        message = "The MariaDB clients of ${unit} need distinct logins, including those in rotation.names.";
      }
      {
        assertion = lib.all validLogin loginNames;
        message = "MariaDB ${unit} cannot use these client logins, which are reserved, longer than 128 bytes, end in a space or contain control characters: ${lib.concatMapStringsSep ", " (login: "\"${login}\"") (lib.filter (login: !validLogin login) loginNames)}";
      }
      {
        assertion = lib.all validDatabase databaseNames;
        message = "MariaDB ${unit} cannot grant access to these databases: ${lib.concatStringsSep ", " (lib.filter (database: !validDatabase database) databaseNames)}. System schemas are reserved, and a name has at most 64 bytes, where _, % and \\ count twice, without control characters or a trailing space.";
      }
      {
        assertion = lib.all (grant: !lib.elem "ALL PRIVILEGES" grant.privileges || lib.subtractLists ["ALL PRIVILEGES" "GRANT OPTION"] grant.privileges == []) grants;
        message = "In the MariaDB client privileges of ${unit}, combine ALL PRIVILEGES only with GRANT OPTION.";
      }
    ];
    idr.secrets-used = map (c: c.psk) peers;
    idr.mesh.peers = lib.mkIf mesh.enable (lib.mkMerge (map (c: {
        ${c.meshId} = {
          inherit (c) psk;
          inbound.mariadb = {
            proto = "tcp";
            inherit (cfg) port;
          };
        };
      })
      peers));
  };
}
