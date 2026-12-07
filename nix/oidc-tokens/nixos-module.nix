# Tokens that the machine gets from an OIDC issuer, as a client of its own or
# for a user who confirms it once, each kept current in its files by a service.
top: {
  config,
  lib,
  options,
  pkgs,
  ...
}: let
  inherit (lib) mkOption types;
  cfg = config.idr.oidc-tokens;
  renew = pkgs.writers.writeNu "idr-oidc-token" (builtins.readFile ./renew.nu);
  unit = name: "idr-oidc-token-${name}";
  # Apart from every token's unit, whatever the token's name.
  renewed = name: "idr-oidc-renewed-${name}";
  directory = name: "/run/${unit name}";
  groupOf = name: top.idr-lib.secretGroup "oidc-token-${name}";
  # Only the token's service has it, and writes the directory with it.
  writerOf = name: top.idr-lib.secretGroup "oidc-writer-${name}";
  # A file is a secret of the machine: a file of its own, which the token's
  # service keeps.
  declared = name: file: "oidc-token-${name}-${file}";
  pairs = lib.concatLists (lib.mapAttrsToList (name: token:
    map (file: {inherit name file;}) (lib.attrNames token.files))
  cfg);
  word = value: builtins.match "[A-Za-z0-9_-]+" value != null;
  confidential = lib.filterAttrs (_: token: token.clientSecret != null) cfg;
  logins = lib.filterAttrs (_: token: token.grant == "device_code") cfg;
in {
  key = toString ./nixos-module.nix;

  options.idr.oidc-tokens = mkOption {
    default = {};
    description = ''
      The machine's OIDC tokens, by name, for what calls without a login at
      each use, as the nix-daemon. A service gets each from its issuer, and
      the next when two thirds of its life have passed.
    '';
    example = lib.literalExpression ''
      {
        ci = {
          issuer = "https://auth.example.com";
          clientId = "ci-1";
          clientSecret = config.idr.secrets.ci-oidc-client;
          files.token.template = "$ACCESS_TOKEN";
        };
      }
    '';
    type = types.attrsOf (types.submodule ({name, ...}: let
      token = name;
    in {
      options = {
        issuer = mkOption {
          type = types.str;
          example = "https://auth.example.com";
          description = "The issuer, which names its token endpoint at `/.well-known/openid-configuration`.";
        };
        clientId = mkOption {
          type = types.str;
          description = "The client that the issuer has for this machine, with the grant of `grant`.";
        };
        grant = mkOption {
          type = types.enum ["client_credentials" "device_code"];
          default = "client_credentials";
          description = ''
            How the service gets its tokens. With `client_credentials`, they
            are the client's own, for its secret. With `device_code`, they
            are a user's: the service shows a code in its status, which the
            user confirms once in a browser on any device, and gets the next
            tokens with the refresh token that it keeps from then on.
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
            with HTTP Basic authentication; null for a public client. A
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
            reload target and restarts the services that list the restart
            target in `idr.secrets-restarts`.
          '';
          type = types.attrsOf (types.submodule ({name, ...}: let
            secret = config.idr.secrets.${declared token name};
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
          default = groupOf name;
          defaultText = lib.literalMD "a group of the token's own";
          description = "The group that reads the token's files, besides root.";
        };
      };
    }));
  };

  config = lib.mkMerge [
    # A login survives the root reset. A dynamic user's state is below
    # /var/lib/private.
    (lib.optionalAttrs (options.environment ? persistence) {
      environment.persistence = lib.mkIf ((config.idr.preset.impermanence.enable or false) && logins != {}) {
        ${config.idr.preset.impermanence.persistDir or "/persist"}.directories =
          map (name: {
            directory = "/var/lib/private/${unit name}";
            user = "root";
            group = "root";
            mode = "0700";
          })
          (lib.attrNames logins);
      };
    })
    {
      assertions =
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
        pairs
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
        pairs
        ++ [
          {
            assertion = lib.allUnique (map ({
              name,
              file,
            }:
              declared name file)
            pairs);
            message = "idr.oidc-tokens: a file's secret is named oidc-token-<token>-<file>, which two files share here; rename one of their tokens or files.";
          }
        ];

      idr.secrets = lib.listToAttrs (map ({
        name,
        file,
      }:
        lib.nameValuePair (declared name file) {
          path = "${directory name}/${file}";
          group = groupOf name;
        })
      pairs);
      # Only the service writes the directory, not the files' readers, who
      # pass through it to the files that their group reads.
      systemd.tmpfiles.settings.idr-secrets = lib.mapAttrs' (name: _:
        lib.nameValuePair (directory name) (lib.mkForce {
          d = {
            mode = "0771";
            user = "root";
            group = writerOf name;
          };
        })) (lib.filterAttrs (_: token: token.files != {}) cfg);
      idr.secrets-used = lib.mapAttrsToList (_: token: token.clientSecret) confidential;
      idr.secrets-restarts =
        lib.mapAttrsToList (name: token: {
          service = unit name;
          target = token.clientSecret.restartTarget;
        })
        confidential;
      users.groups =
        lib.concatMapAttrs (name: _: {
          ${groupOf name} = {};
          ${writerOf name} = {};
        })
        cfg;

      systemd.services =
        lib.concatMapAttrs (name: token: {
          ${unit name} = {
            description = "OIDC token ${name} of the machine";
            wantedBy = ["multi-user.target"];
            # The login is kept below a mount on a machine that resets its root.
            unitConfig.RequiresMountsFor = lib.mkIf (token.grant == "device_code") "/var/lib/private/${unit name}";
            wants = ["network-online.target"] ++ lib.optional (token.clientSecret != null) token.clientSecret.restartTarget;
            after = ["network-online.target"] ++ lib.optional (token.clientSecret != null) token.clientSecret.restartTarget;
            path = [pkgs.gettext config.systemd.package];
            serviceConfig = {
              ExecStart = "${renew} ${pkgs.writers.writeJSON "${unit name}.json" {
                inherit (token) issuer clientId grant parameters claims;
                directory = directory name;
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
              # The service tells in its status what it waits for.
              NotifyAccess = "all";
              # A user's login lasts with the refresh token that the service
              # keeps.
              StateDirectory = lib.mkIf (token.grant == "device_code") (unit name);
              StateDirectoryMode = "0700";
              # New files get the group that reads them.
              Group = groupOf name;
              SupplementaryGroups = [(writerOf name)];
              ReadWritePaths = lib.optional (token.files != {}) (directory name);
              UMask = "0027";
            };
          };
          # Root tells the files' followers of each token: it restarts the
          # services listed for the files, as a deployment does for the
          # secrets that it changes, and reloads the files' reload targets,
          # with which the machine generates anew the secrets made from them.
          ${renewed name} = {
            description = "Reload and restart for a new OIDC token ${name}";
            serviceConfig = {
              Type = "oneshot";
              # Reloads come first: systemctl fails for a listed unit that is
              # masked or missing, and a oneshot stops at its failing command.
              ExecStart = let
                systemctl = "${config.systemd.package}/bin/systemctl --no-block";
                files = lib.attrValues token.files;
                restarted = lib.unique (lib.concatMap (file: config.idr.secrets-restarted.${file.restartTarget} or []) files);
              in
                lib.optional (files != []) "${systemctl} try-reload-or-restart ${lib.escapeShellArgs (map (file: file.reloadTarget) files)}"
                ++ lib.optional (restarted != []) "${systemctl} try-restart ${lib.escapeShellArgs restarted}";
            };
          };
        })
        cfg;
      systemd.paths = lib.mapAttrs' (name: _:
        lib.nameValuePair (renewed name) {
          wantedBy = ["multi-user.target"];
          pathConfig.PathChanged = "${directory name}/.renewed";
        })
      (lib.filterAttrs (_: token: token.files != {}) cfg);
    }
  ];
}
