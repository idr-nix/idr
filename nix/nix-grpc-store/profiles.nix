# Profiles of the grpc:// store: how to reach a store or farm, by name. Their
# options, the store URI that each becomes and the file that the
# nix-grpc-store command reads, for a machine's client and for a development
# shell alike. The URI names the files of credentials, never what is in them.
{lib}: let
  inherit (lib) mkOption types;

  # Upstream's parameters whose values are credentials: they must not be in
  # the store, which every user reads.
  privateParameters = ["client-key" "token-file"];
  privateFileMessage = name: parameter: "profile ${name}: ${parameter} must not be in the Nix store; give it as a runtime secret or as a string path outside it.";

  encoding = import ./uri.nix {inherit lib;};
in rec {
  # The options of a profile. `file` is the type of the files that a
  # parameter may name; `pathOf value` is where such a file is when the
  # profile is used.
  module = {
    file,
    pathOf,
  }: {
    name,
    config,
    ...
  }: let
    # A parameter as Nix reads it in the URI.
    value = parameter: v:
      if lib.elem parameter privateParameters && lib.isPath v
      then throw (privateFileMessage name parameter)
      else if lib.isBool v
      then lib.boolToString v
      else if lib.isList v
      then lib.concatStringsSep " " v
      else if lib.isInt v || lib.isString v
      then toString v
      else pathOf v;
  in {
    options = {
      address = mkOption {
        type = types.str;
        example = "farm.example.com:443";
        description = "`host:port` of the store, its ingress or the farm's balancer. Without a port, the client connects to 443.";
      };
      parameters = mkOption {
        type = types.attrsOf (types.nullOr (types.oneOf [types.bool types.int types.str (types.listOf types.str) file]));
        default = {};
        example = lib.literalExpression ''
          {
            client-cert = "/var/lib/ci/client.crt";
            client-key = config.idr.secrets.ci-key;
            max-connections = 4;
          }
        '';
        description = ''
          Parameters of the store URI, by the names that nix-grpc-store and
          Nix give them: those of the grpc:// store, as `ca-cert`,
          `client-cert`, `client-key`, `token-file`, `insecure`, `system`
          or `restart-grace`, and those that every Nix store has, as
          `max-connections` or `priority`. A file, as of `client-key` or
          `token-file`, may be a runtime secret on a machine, which becomes
          its path; a value of `null` leaves the parameter out. A build
          machine's own `system` takes the place of the profile's.
        '';
      };
      login = mkOption {
        default = null;
        description = ''
          How `nix-grpc-store login <profile>` gets a user's own token,
          which the profile then uses, from the user's
          `$XDG_STATE_HOME/nix-grpc-store/<profile>.token`. A profile can
          also present an explicit client certificate and key. Use either
          `login` or `token-file` to supply the bearer token.
          Login saves the selected token. Rerun it when the token expires.
        '';
        type = types.nullOr (types.submodule {
          options = {
            issuer = mkOption {
              type = types.str;
              example = "https://auth.example.com";
              description = "The issuer, which tells its endpoints at `/.well-known/openid-configuration`.";
            };
            clientId = mkOption {
              type = types.str;
              description = "The public client that the issuer registers for this use.";
            };
            audience = mkOption {
              type = types.nullOr types.str;
              default = null;
              description = "The audience to ask for, which the daemon's provider names.";
            };
            scopes = mkOption {
              type = types.listOf types.str;
              default = ["openid"];
              description = "Scopes to ask the issuer for.";
            };
            flow = mkOption {
              type = types.enum ["browser" "device"];
              default = "browser";
              description = ''
                `browser` uses authorization code with S256 PKCE and the
                redirect `http://127.0.0.1:18581/callback`. `device` uses
                the device authorization grant.
              '';
            };
            token = mkOption {
              type = types.enum ["access" "id"];
              default = "access";
              description = "Which of the issuer's tokens to keep: it must be a JWT.";
            };
          };
        });
      };
      uri = mkOption {
        type = types.str;
        readOnly = true;
        description = "The store URI, with `parameters`. It names files, never what is in them.";
      };
      query = mkOption {
        type = types.attrsOf types.str;
        readOnly = true;
        internal = true;
        description = "The parameters as the URI has them.";
      };
    };
    config = {
      query = lib.mapAttrs value (lib.filterAttrs (_: v: v != null) config.parameters);
      uri = uriOf config {};
    };
  };

  # The URI of a profile, with further parameters that take the place of its
  # own.
  uriOf = profile: extra: let
    query = lib.mapAttrsToList (key: v: "${encoding.component key}=${encoding.queryValue v}") (profile.query // extra);
  in "grpc://${profile.address}${lib.optionalString (query != []) "?${lib.concatStringsSep "&" query}"}";

  # Whether a profile's user token takes the place of credentials, which it
  # then lacks.
  userToken = profile: profile.login != null && !(profile.query ? token-file);

  # What is wrong with a profile, as messages.
  problems = name: profile: let
    where = "profile ${name}";
    literals = lib.filter (parameter: lib.isPath (profile.parameters.${parameter} or null)) privateParameters;
    privateFileMessages = map (privateFileMessage name);
    # An empty parameter is no parameter, as for the client.
    q = lib.filterAttrs (_: v: v != "") profile.query;
    inStore = parameter: let
      v = profile.parameters.${parameter} or null;
    in
      v != null && lib.hasPrefix "${builtins.storeDir}/" (q.${parameter} or "");
  in
    if literals != []
    then privateFileMessages literals
    else
      lib.optional ((q ? client-cert) != (q ? client-key)) "${where}: client-cert and client-key go together."
      ++ lib.optional (lib.elem (q.insecure or "false") ["true" "yes" "1"] && (q ? token-file || profile.login != null)) "${where}: insecure sends no token, which needs TLS."
      ++ lib.optional (profile.login != null && (profile.query ? token-file)) "${where}: login supplies the token; leave token-file out."
      ++ privateFileMessages (lib.filter inStore privateParameters);

  # The file that the nix-grpc-store command reads: by profile, its URI,
  # address and login, and whether a user's own token completes it.
  json = profiles:
    builtins.toJSON (lib.mapAttrs (_: profile: {
        inherit (profile) uri address login;
        userToken = userToken profile;
      })
      profiles);

  # The profiles file of a development shell or CI, from profiles as
  # `idr.nix-grpc-store.client.profiles` has them, without runtime secrets.
  file = pkgs: profiles: let
    evaluated = lib.evalModules {
      modules = [
        {
          options.profiles = mkOption {
            type = types.attrsOf (types.submodule (module {
              file = types.either types.path types.str;
              pathOf = v: "${v}";
            }));
          };
          config.profiles = profiles;
        }
      ];
    };
    all = evaluated.config.profiles;
    wrong = lib.concatLists (lib.mapAttrsToList problems all);
  in
    if wrong != []
    then throw "nix-grpc-store profiles: ${lib.concatStringsSep " " wrong}"
    else pkgs.writeText "nix-grpc-store-profiles.json" (json all);
}
