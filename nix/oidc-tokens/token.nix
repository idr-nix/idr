# What the tokens of a machine and those of a workload share: a token's
# options, the assertions on them, the names of its parts and the unit that
# keeps it in its files.
{
  top,
  lib,
}: let
  inherit (lib) mkOption types;
  word = value: builtins.match "[A-Za-z0-9_-]+" value != null;
  pairs = cfg:
    lib.concatLists (lib.mapAttrsToList (name: token:
      map (file: {inherit name file;}) (lib.attrNames token.files))
    cfg);
in rec {
  inherit pairs;

  # A file is a secret of the token's owner: a file of its own, which the
  # token's unit keeps.
  declared = name: file: "oidc-token-${name}-${file}";

  # The parts of the token `name` of the machine, for a null `owner`, or of
  # the workload whose main unit `owner` names. The names of the other parts
  # stay apart from every token's unit, whatever the token's name.
  parts = owner: name: let
    own = what:
      if owner == null
      then "${what}-${name}"
      else "${owner}-${what}-${name}";
    machine = lib.optionalString (owner == null) "idr-";
    unit = machine + own "oidc-token";
  in {
    inherit unit;
    publication = machine + own "oidc-files";
    # Root's units that tell the files' followers of each token.
    renewed = machine + own "oidc-renewed";
    directory = "/run/${unit}";
    group = top.idr-lib.secretGroup (own "oidc-token");
    # Only the token's unit has it, and writes the directory with it.
    writer = top.idr-lib.secretGroup (own "oidc-writer");
    # A dynamic user's state is below /var/lib/private.
    state = "/var/lib/private/${unit}";
  };

  # The type of `idr.oidc-tokens`: `secrets` are the owner's `idr.secrets`,
  # `owner` is as in `parts`, and `extra` gives the options of a token that
  # only one kind of owner has.
  type = {
    secrets,
    owner,
    extra,
  }:
    types.attrsOf (types.submodule ({name, ...}: let
      token = name;
    in {
      options =
        {
          issuer = mkOption {
            type = types.str;
            example = "https://auth.example.com";
            description = "The issuer, which names its token endpoint at `/.well-known/openid-configuration`.";
          };
          clientId = mkOption {
            type = types.str;
            description = "The client that the issuer has for this machine, or workload, with the grant of `grant`.";
          };
          grant = mkOption {
            type = types.enum ["client_credentials" "device_code"];
            default = "client_credentials";
            description = ''
              How the service gets its tokens. With `client_credentials`, they
              are the client's own, for its secret. With `device_code`, they
              are a user's. The service shows a code in its status, which the
              user confirms once in a browser on any device. From then on, it
              gets the next tokens with the refresh token that it keeps.
            '';
          };
          claims = mkOption {
            type = types.attrsOf types.str;
            default = {};
            example = {preferred_username = "alice";};
            description = ''
              Claims that the ID token of a `device_code` login must have, each
              with this value. Whoever confirms the code is the user that the
              machine then acts for: the service refuses anyone else.
            '';
          };
          clientSecret = mkOption {
            type = types.nullOr top.idr-lib.types.secret;
            default = null;
            description = ''
              The secret of a confidential client, which the service presents
              with HTTP Basic authentication. Null for a public client. A
              deployment that changes it restarts the service, and the files
              keep the token meanwhile.
            '';
          };
          parameters = mkOption {
            type = types.attrsOf types.str;
            default = {};
            example = {
              audience = "farm";
              scope = "openid offline_access groups";
            };
            description = "Further fields of the request for the grant, as the issuer takes them: with `device_code`, the scopes, with `offline_access` for the refresh token.";
          };
          files = mkOption {
            default = {};
            example = lib.literalExpression ''
              {
                token.template = "$ACCESS_TOKEN";
                netrc.template = "machine cache.example.com login ci-1 password $ACCESS_TOKEN";
              }
            '';
            description = ''
              Files that the service writes anew with each token, by name: each
              from its `template` or its `exec`. A file is a secret, for an
              option that takes one, with its `path`, `group`, `reloadTarget`
              and `restartTarget`. With each token, the service reloads the
              reload target. It restarts the services that list the restart
              target in `idr.secrets-restarts` and began to start before the
              token.
            '';
            type = types.attrsOf (types.submodule ({name, ...}: let
              secret = secrets.${declared token name};
              field = what: default:
                mkOption {
                  type = types.str;
                  readOnly = true;
                  inherit default;
                  defaultText = lib.literalMD "that of the file's secret";
                  description = "The secret's ${what}.";
                };
            in {
              options = {
                template = mkOption {
                  type = types.nullOr types.str;
                  default = null;
                  example = "Authorization: Bearer $ACCESS_TOKEN";
                  description = "The file's text, in which `$ACCESS_TOKEN` is the token and `$ID_TOKEN` a user's ID token.";
                };
                exec = mkOption {
                  type = types.nullOr types.path;
                  default = null;
                  description = ''
                    A program whose output is the file. It finds the token in
                    the variable `ACCESS_TOKEN` of its environment, and with it
                    `ID_TOKEN`, `EXPIRES_AT`, in seconds since 1970, `CLIENT_ID`
                    and `ISSUER`.
                  '';
                };
                path = field "file" (toString secret.path);
                group = field "group, which reads the file" secret.group;
                reloadTarget = field "target that the service reloads with each token" secret.reloadTarget;
                restartTarget = field "restart target, for `idr.secrets-restarts`" secret.restartTarget;
              };
            }));
          };
          group = mkOption {
            type = types.str;
            readOnly = true;
            default = (parts owner name).group;
            defaultText = lib.literalMD "a group of the token's own";
            description = "The group that reads the token's files, besides root.";
          };
        }
        // extra;
    }));

  assertions = cfg:
    lib.mapAttrsToList (name: _: {
      assertion = word name;
      message = "idr.oidc-tokens.${name}: a token's name is made of letters, digits, _ and -, as its unit and its directory have it.";
    })
    cfg
    ++ map ({
      name,
      file,
    }: let
      given = cfg.${name}.files.${file};
    in {
      assertion = word file && (given.template == null) != (given.exec == null);
      message = "idr.oidc-tokens.${name}.files.${file}: a file has a name of letters, digits, _ and -, and either template or exec.";
    })
    (pairs cfg)
    ++ lib.mapAttrsToList (name: token: {
      assertion = token.grant != "client_credentials" || token.clientSecret != null && token.claims == {};
      message = "idr.oidc-tokens.${name}: the client credentials grant needs clientSecret, and has no user for claims.";
    })
    cfg
    ++ map ({
      name,
      file,
    }: {
      assertion = cfg.${name}.grant == "device_code" || !(lib.hasInfix "ID_TOKEN" (toString cfg.${name}.files.${file}.template));
      message = "idr.oidc-tokens.${name}.files.${file}: the client credentials grant gives no ID token for $ID_TOKEN.";
    })
    (pairs cfg)
    ++ [
      {
        assertion = lib.allUnique (map ({
          name,
          file,
        }:
          declared name file)
        (pairs cfg));
        message = "idr.oidc-tokens: a file's secret is named oidc-token-<token>-<file>, which two files share here; rename one of their tokens or files.";
      }
    ];

  # The files of the tokens of `cfg` as secrets of their owner.
  secrets = owner: cfg:
    lib.listToAttrs (map ({
      name,
      file,
    }: let
      part = parts owner name;
    in
      lib.nameValuePair (declared name file) {
        path = "${part.directory}/${file}";
        inherit (part) group;
      })
    (pairs cfg));

  # The unit that keeps the token `name` of `owner` in its files, a
  # dynamic user of its own: `of` says whose the token is. With `resume`, a
  # start with a token in the files gets the next only when it is due.
  unit = {
    pkgs,
    systemd,
    owner,
    of,
    name,
    token,
    resume,
  }: let
    part = parts owner name;
    renew = pkgs.writers.writeNu "idr-oidc-token" (builtins.readFile ./renew.nu);
    proxy = token.proxy or null;
    followed = map (secret: secret.restartTarget) (lib.filter (secret: secret != null) [token.clientSecret proxy]);
    publication = lib.optional (token.files != {}) "${part.publication}.service";
  in {
    description = "OIDC token ${name} of ${of}";
    # The login is kept below a mount on a machine that resets its root.
    unitConfig.RequiresMountsFor = lib.mkIf (token.grant == "device_code") part.state;
    wants = followed;
    requires = publication;
    after = followed ++ publication;
    path = [pkgs.gettext systemd];
    serviceConfig = {
      ExecStart = "${renew} ${pkgs.writers.writeJSON "${part.unit}.json" {
        inherit (token) issuer clientId grant parameters claims;
        inherit resume;
        inherit (part) directory;
        files =
          lib.mapAttrsToList (file: given: {
            name = file;
            inherit (given) template exec;
          })
          token.files;
      }}";
      Restart = "always";
      RestartSec = 10;
      DynamicUser = true;
      LoadCredential = lib.optional (token.clientSecret != null) "client-secret:${token.clientSecret.path}";
      # Read by systemd, as root.
      EnvironmentFile = lib.optional (proxy != null) proxy.path;
      # The service tells in its status what it waits for.
      NotifyAccess = "all";
      # A user's login lasts with the refresh token that the service
      # keeps.
      StateDirectory = lib.mkIf (token.grant == "device_code") part.unit;
      StateDirectoryMode = "0700";
      # New files get the group that reads them.
      Group = part.group;
      SupplementaryGroups = [part.writer];
      ReadWritePaths = lib.optional (token.files != {}) part.directory;
      UMask = "0027";
    };
  };
}
