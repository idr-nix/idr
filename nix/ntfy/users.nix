top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkOption types;
  inherit (top.idr-lib) passwordOverlap secretFrom;
  pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
  cfg = config.idr.ntfy;
  mesh = config.idr.mesh;
  unit = config.systemd.unitName;
  clients = lib.attrValues cfg.clients;
  peers = lib.filter (c: c.meshId != null && c.psk != null) clients;
  local = peers == [] && cfg.ingress.gateways == [];
  port = toString cfg.port;
  listeners = ["[::]:${port}" ":${port}"] ++ lib.optionals local ["[::1]:${port}" "127.0.0.1:${port}" "0.0.0.0:${port}"];
  users = lib.attrValues cfg.users;
  tokens = lib.concatMap (user: lib.attrValues user.tokens) users;
  identity = kind: fields: "svc-${unit}--ntfy-${kind}-${top.idr-lib.shortHash 16 (builtins.toJSON fields)}";

  # Even token-only accounts require a bcrypt hash. Discard the random
  # password after hashing, sharing the work across such accounts.
  hash = name: password:
    secretFrom (identity "hash" name) {
      secrets = lib.optionalAttrs (password != null) {PASSWORD = password;};
      exec = pkgs.writers.writeNu "ntfy-user-hash" ''
        let password = ${
          if password == null
          then ''^${lib.getExe pkgs.openssl} rand -hex 32 | str trim''
          else ''$env.PASSWORD | str replace --regex '\r?\n$' ""''
        }
        if ($password | is-empty) or ($password =~ '[\n\r]') or ($password | encode utf-8 | bytes length) > 72 {
          error make {msg: "ntfy requires a single-line password of 1 to 72 bytes"}
        }
        [$password $password] | str join "\n" | ^${lib.getExe cfg.package} user hash
          | str trim | save $env.out
      '';
    };
  discarded = hash null null;
  userLine = name: user:
    secretFrom (identity "user" name) {
      secrets.HASH =
        if user.passwordHash != null
        then user.passwordHash
        else if user.password != null
        then hash name user.password
        else discarded;
      template = "${name}:$HASH:${user.role}";
    };
  tokenFile = user: label: position: token:
    secretFrom (identity "token" [user label position]) {
      secrets.TOKEN = token;
      exec = pkgs.writers.writeNu "ntfy-token" (builtins.readFile ./token.nu);
    };
  tokenLines = user: options:
    lib.concatLists (lib.mapAttrsToList (label: token:
      lib.imap0 (position: value:
        secretFrom (identity "entry" [user label position]) {
          secrets.VALUE = tokenFile user label position value;
          template = "${user}:$VALUE:${label}";
        })
      (passwordOverlap token))
    options.tokens);
  selected = client:
    if client.user == null || client.token == null
    then null
    else cfg.users.${client.user}.tokens.${client.token} or null;
  secretOption = description:
    mkOption {
      inherit description;
      type = types.nullOr top.idr-lib.types.secret;
      default = null;
    };
in {
  _class = "service";
  key = toString ./users.nix;
  imports = [
    (lib.modules.importApply ./client-options.nix top)
    (top.idr-lib.blockSecretRotation "ntfy on ${unit} takes one password per login. Use overlapping tokens for applications."
      (lib.concatMap (u: [u.password u.passwordHash]) users))
    (top.idr-lib.blockSecretRotation "For overlapping ntfy tokens on ${unit}, set generate.password.length = 29."
      (lib.filter (token: !top.idr-lib.rotatingPassword token) tokens))
  ];

  options.idr.ntfy = {
    userLines = mkOption {
      type = types.listOf top.idr-lib.types.secret;
      readOnly = true;
      internal = true;
      visible = false;
      description = "Local auth-users rows with machine-specific bcrypt salts.";
    };
    users = mkOption {
      default = {};
      description = "Provisioned ntfy accounts by login. Removing an account would erase its state, so leave the account declared when revoking access.";
      type = types.attrsOf (types.submodule ({
        name,
        config,
        ...
      }: {
        options = {
          role = mkOption {
            type = types.enum ["user" "admin"];
            default = "user";
            description = "The ntfy account role. An admin has access to all topics.";
          };
          password = secretOption "A login password that ntfy hashes on the machine. Omit both password and passwordHash for a token-only account.";
          passwordHash = secretOption "The bcrypt hash from ntfy user hash, instead of password.";
          access = mkOption {
            type = types.attrsOf (types.enum ["read-only" "write-only" "read-write" "deny-all"]);
            default = {};
            description = "Permissions by ntfy topic pattern, with * as a wildcard.";
          };
          tokens = mkOption {
            type = types.attrsOf top.idr-lib.types.secret;
            default = {};
            description = "Access tokens by label. Supply an ntfy token or generate.password.length = 29. Rotating generated tokens also accept the next token and retain the predecessor for 48 hours.";
          };
          tokenFiles = mkOption {
            type = types.attrsOf top.idr-lib.types.secret;
            readOnly = true;
            description = "Current tokens including the tk_ prefix, as secrets for local consumers.";
          };
        };
        config.tokenFiles = lib.mapAttrs (label: tokenFile name label 0) config.tokens;
      }));
    };

    clients = mkOption {
      default = {};
      description = "Applications connecting over the mesh or sharing the server's network namespace. Supply user and token together to grant the application one of the declared tokens.";
      type = types.attrsOf (types.submodule ({name, ...}: let
        client = cfg.clients.${name};
      in {
        options = {
          meshId = mkOption {
            type = types.nullOr (types.strMatching "[0-9a-f]{12}");
            default = null;
            description = "Application mesh ID. Omit with psk for a local client.";
          };
          psk = secretOption "WireGuard preshared key shared with the application.";
          user = mkOption {
            type = types.nullOr types.nonEmptyStr;
            default = null;
            description = "The declared user whose token the application reads.";
          };
          token = mkOption {
            type = types.nullOr types.nonEmptyStr;
            default = null;
            description = "The label in users.<user>.tokens. Omit with user for an application providing its own credentials.";
          };
          module = mkOption {
            type = types.deferredModule;
            readOnly = true;
            description = "Application module providing idr.ntfy-client.<name> with connection settings and the selected token.";
          };
        };
        config.module = lib.modules.importApply ./client.nix {
          inherit top name;
          inherit (client) meshId;
          token = selected client;
          server = {
            inherit unit;
            inherit (mesh) id;
            inherit (cfg) port;
            inherit (config.idr.network) namespace;
            peer = mesh.peers.${client.meshId}.module or (throw "Enable the mesh and set idr.ntfy.clients.${name}.psk on ${unit}.");
          };
        };
      }));
    };
  };

  config = {
    assertions = [
      {
        assertion = lib.all (user: user != "everyone" && builtins.match "[-_.+@a-zA-Z0-9]+" user != null) (lib.attrNames cfg.users);
        message = "Use ntfy login names other than everyone in idr.ntfy.users on ${unit}.";
      }
      {
        assertion = lib.all (user: user.passwordHash == null || user.password == null) users;
        message = "Give each ntfy user on ${unit} either password or passwordHash.";
      }
      {
        assertion = lib.all (user: user.access == {} || (user.role == "user" && lib.all (topic: builtins.match "[-_*A-Za-z0-9]{1,64}" topic != null) (lib.attrNames user.access))) users;
        message = "Use ntfy topic patterns and grant access only to regular users on ${unit}.";
      }
      {
        assertion = lib.all (user: lib.all (label: builtins.match "[^$:\r\n]+" label != null) (lib.attrNames user.tokens)) users;
        message = "An ntfy token label on ${unit} must be a nonempty line without dollars or colons.";
      }
      {
        assertion = lib.all (token: !(token ? generation) || token.generation.generate ? script || (token.generation.generate.password.length or 0) == 29) tokens;
        message = "For generated ntfy tokens on ${unit}, set generate.password.length = 29 or provide a token generator script.";
      }
      {
        assertion = lib.all (c: (c.user == null && c.token == null) || selected c != null) clients;
        message = "Select both a user and one of their declared token labels per client on ${unit}, or neither.";
      }
      {
        assertion = lib.all (c: (c.meshId == null) == (c.psk == null)) clients && (peers == [] || (mesh.enable && lib.all (c: c.meshId != mesh.id) peers));
        message = "Set meshId and psk together on ${unit} for mesh applications distinct from the server.";
      }
      {
        assertion = lib.all (c: selected c == null || selected c ? source) peers;
        message = "The application token of a mesh client on ${unit} must have a source for its own machine.";
      }
      {
        assertion = (clients == [] && local) || lib.any (address: lib.elem (lib.trim address) listeners) (lib.splitString "," (cfg.settings.listen-http or ""));
        message = "Serve ntfy HTTP on its configured port using [::] for mesh clients and the ingress, or loopback for local clients.";
      }
    ];

    idr.ntfy.userLines = lib.mapAttrsToList userLine cfg.users;
    idr.ntfy.settings = lib.mkIf (cfg.users != {}) {
      auth-access = lib.concatLists (lib.mapAttrsToList (name: user:
        lib.mapAttrsToList (topic: permission: "${name}:${topic}:${permission}") user.access)
      cfg.users);
      auth-tokens = lib.concatLists (lib.mapAttrsToList tokenLines cfg.users);
    };
    idr.secrets-used =
      map (client: client.psk) peers
      ++ tokens
      ++ lib.concatMap (user:
        lib.filter (v: v != null) [user.password user.passwordHash])
      users;
    idr.mesh.peers = lib.mkIf mesh.enable (lib.mkMerge (map (client: {
        ${client.meshId} = {
          inherit (client) psk;
          inbound.ntfy = {
            proto = "tcp";
            inherit (cfg) port;
          };
        };
      })
      peers));
  };
}
