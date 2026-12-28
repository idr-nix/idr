top: {
  config,
  lib,
  systemdPackage,
  options,
  ...
}: let
  inherit (lib) types mkOption mkDefault;
  inherit (top.idr-lib) isSecret;
  system = systemdPackage.stdenv.hostPlatform.system;
  pkgs = top.inputs.nixpkgs.legacyPackages.${system};
  unit = config.systemd.unitName;
  c = config.idr.glitchtip;
  s = c.settings;
  pkg = c.package;
  home = "${pkg}/lib/glitchtip";
  python = pkg.python;
  inherit (config.idr) mesh;
  rolling = mesh.enable && mesh.rolling.enable;
  instance = "gt-${builtins.substring 0 18 (builtins.hashString "sha256" unit)}";
  domain = lib.removeSuffix "/" s.GLITCHTIP_DOMAIN;
  parsed = builtins.match "https?://([a-zA-Z0-9.-]+|[[][0-9a-fA-F:]+[]])(:([0-9]{1,5}))?" domain;
  port =
    if parsed == null
    then null
    else lib.elemAt parsed 2;
  host =
    if parsed == null
    then ""
    else lib.head parsed;
  authority = lib.removePrefix "http://" (lib.removePrefix "https://" domain);
  oidc = c.oidc != null;
  scalar = types.oneOf [types.str types.bool types.int top.idr-lib.types.settingsSecret];
  value = types.oneOf [scalar types.float (types.listOf value) (types.attrsOf value)] // {description = "GlitchTip JSON value or secret";};
  attrs = types.attrsOf;
  sub = opts: types.submodule {options = opts;};
  opt = type: description: mkOption {inherit type description;};
  set = type: description:
    mkOption {
      type = attrs type;
      default = {};
      inherit description;
    };
  strings = description:
    mkOption {
      type = types.listOf types.str;
      default = [];
      inherit description;
    };
  orgs = c.provision.organizations;
  projects = lib.concatMap (org: lib.attrValues org.projects) (lib.attrValues orgs);
  keys = lib.concatMap (p: lib.attrValues p.keys) projects;
  find = x:
    if isSecret x
    then [x]
    else if lib.isAttrs x
    then find (lib.attrValues x)
    else if lib.isList x
    then lib.concatMap find x
    else [];
  sessionAge = s.SESSION_COOKIE_AGE or 1209600;
  lifetime =
    if lib.isInt sessionAge
    then sessionAge
    else if lib.isString sessionAge && builtins.match "[0-9]+" sessionAge != null
    then lib.toIntBase10 sessionAge
    else 1209600;
  # An old replica can sign a token until the end of the deployment.
  managed = top.idr-lib.passwordOverlapFor (c.maxSignedLifetime + 172800) s.SECRET_KEY;
  fallbacks = lib.tail managed ++ c.secretKeyFallbacks;
  settingsSecrets = lib.unique (find s ++ fallbacks);
  raw = {
    version = 1;
    organizations = orgs;
    oidc =
      if oidc
      then {inherit (c.oidc) issuer clientId clientSecret;}
      else null;
  };
  provisionSecrets = lib.unique (find raw);
  cred = prefix: list: x: prefix + toString (lib.lists.findFirstIndex (y: x.path == y.path) null list);
  ref = x: {__credential = cred "provision" provisionSecrets x;};
  source = pkgs.writeText "glitchtip.json" (builtins.toJSON (top.idr-lib.mapSettingsSecrets ref raw));
  declaration =
    pkgs.runCommand "glitchtip-checked.json" {
      inherit (environment) PYTHONPATH DJANGO_SETTINGS_MODULE;
      SECRET_KEY = "build-validation";
      ALLOWED_HOSTS = host;
      GLITCHTIP_ALLOW_PRIVATE_IPS = lib.boolToString (lib.elem (s.GLITCHTIP_ALLOW_PRIVATE_IPS or false) [true 1 "True" "true"]);
      GLITCHTIP_UPTIME_ALLOW_PRIVATE_IPS = lib.boolToString (lib.elem (s.GLITCHTIP_UPTIME_ALLOW_PRIVATE_IPS or false) [true 1 "True" "true"]);
    } ''
      cd ${home}
      ${lib.getExe pkg} idr_apply --validate ${source}
      cp ${source} "$out"
    '';
  meshDecl = mesh.declarations.glitchtip;
  loaded = "/run/${instance}-apply/loaded.json";
  credentials = prefix: list: map (x: "${cred prefix list x}:${toString x.path}") list;
  targets = list: lib.unique (map (x: x.restartTarget) list);
  mainCreds = credentials "setting" settingsSecrets;
  environment =
    lib.mapAttrs (_: x:
      if lib.isBool x
      then lib.boolToString x
      else toString x) (lib.filterAttrs (_: x: !isSecret x) s)
    // {
      PYTHONPATH = "${pkgs.linkFarm "glitchtip-modules" [
        {
          name = "idr_gt";
          path = ./idr_gt;
        }
      ]}:${home}:${python.pkgs.makePythonPath pkg.propagatedBuildInputs}";
      ALLOWED_HOSTS = s.ALLOWED_HOSTS or host;
      # GlitchTip adds this address to the host list for local probes.
      POD_IP = s.POD_IP or "[::1]";
      GLITCHTIP_DOMAIN = domain;
      DJANGO_SETTINGS_MODULE = "idr_gt.settings";
      IDR_SECRET_ENV = builtins.toJSON (lib.mapAttrs (_: cred "setting" settingsSecrets) (lib.filterAttrs (_: isSecret) s));
      IDR_FALLBACKS = builtins.toJSON (map (cred "setting" settingsSecrets) fallbacks);
      IDR_OIDC = lib.boolToString oidc;
      GLITCHTIP_VERSION = pkg.version;
      GRANIAN_HOST = "::";
      GRANIAN_PORT = toString c.port;
      PYTHONUNBUFFERED = "1";
    };
  ingress = lib.filter (g: g.ingress != null) (lib.attrValues config.idr.envoy.gateways);
  cluster = "${mesh.id}-glitchtip";
  common = {
    DynamicUser = true;
    PrivateTmp = true;
    WorkingDirectory = home;
    Restart = "always";
    RestartSec = "5s";
  };
in {
  _class = "service";
  key = toString ./service-module.nix;
  imports = with top.self.modules.service; [
    preset
    envoy-gateways
    telemetry
    (top.idr-lib.blockSecretRotation "GlitchTip on ${unit} needs the signing keys of unexpired sessions and tokens. Stage new keys in secretKeyFallbacks."
      (lib.optional (!top.idr-lib.rotatingPassword s.SECRET_KEY) s.SECRET_KEY ++ c.secretKeyFallbacks))
  ];
  options.idr.envoy.gateways = mkOption {
    type = attrs (types.submodule {
      options.ingress = mkOption {
        type = types.nullOr (types.submodule ({config, ...}: {
          config.envoy = {
            meshClusters.${cluster} = {
              peer = mesh.id;
              inherit (c) port;
            };
            resources.routes = [
              {
                name = config.routes;
                virtual_hosts = [
                  {
                    name = cluster;
                    domains = [authority];
                    routes = [
                      {
                        match.path_separated_prefix = "/metrics";
                        direct_response.status = 404;
                      }
                      {
                        match.prefix = "/";
                        route = {
                          inherit cluster;
                          timeout = "90s";
                        };
                      }
                    ];
                  }
                ];
              }
            ];
          };
        }));
      };
    });
  };
  options.idr.glitchtip = {
    package = mkOption {
      type = types.package;
      default =
        if oidc
        then top.self.packages.${system}.glitchtip-oidc
        else pkgs.glitchtip;
      defaultText = lib.literalMD "GlitchTip from nixpkgs, with automatic login when OIDC is configured.";
      description = "GlitchTip backend and matching frontend.";
    };
    port = mkOption {
      type = types.port;
      default = 8000;
      description = "HTTP port in the service's network namespace.";
    };
    settings = mkOption {
      type = types.submodule {
        freeformType = attrs scalar;
        options = {
          SECRET_KEY = opt top.idr-lib.types.secret "Shared Django signing key.";
          GLITCHTIP_DOMAIN = opt types.str "Public HTTP or HTTPS origin.";
        };
      };
      description = "GlitchTip environment variables, including secret references.";
    };
    maxSignedLifetime = mkOption {
      type = types.ints.unsigned;
      default = lib.max lifetime 259200;
      defaultText = "The longer of SESSION_COOKIE_AGE (14 days by default) and 3 days.";
      description = "Longest lifetime in seconds of sessions and tokens signed with SECRET_KEY. IDR retains the previous generated key for this interval plus two days.";
    };
    secretKeyFallbacks = mkOption {
      type = types.listOf top.idr-lib.types.secret;
      default = [];
      description = "Additional signing keys accepted during rotation.";
    };
    oidc = mkOption {
      default = null;
      description = "Instance-wide OpenID Connect login for declared email addresses.";
      type = types.nullOr (sub {
        issuer = opt (types.strMatching "https://[^?#]+") "Provider issuer URL.";
        clientId = opt types.nonEmptyStr "Client identifier.";
        clientSecret = opt top.idr-lib.types.secret "Client secret.";
        callback = mkOption {
          type = types.str;
          readOnly = true;
          default = "${domain}/accounts/oidc/idr/login/callback/";
          defaultText = lib.literalMD "The allauth callback under the public origin.";
          description = "Redirect URI registered with the issuer.";
        };
        autheliaClient = mkOption {
          type = types.attrs;
          readOnly = true;
          default = {
            client_id = c.oidc.clientId;
            redirect_uris = [c.oidc.callback];
            scopes = ["openid" "email" "profile"];
            require_pkce = true;
            pkce_challenge_method = "S256";
            token_endpoint_auth_method = "client_secret_basic";
          };
          defaultText = lib.literalMD "Client registration derived from the issuer settings.";
          description = "Authelia client attributes to combine with its secret digest and authorization policy.";
        };
      });
    };
    provision.organizations = set (types.submodule ({name, ...}: {
      options = {
        name = mkOption {
          type = types.str;
          default = name;
          description = "Organization display name.";
        };
        members = set (types.enum ["owner" "manager" "admin" "member"]) "Organization role by email.";
        teams = set (sub {members = strings "Email addresses of team members.";}) "Teams by slug.";
        monitors = set (attrs value) "Monitor inputs by name with an optional project slug and environment name.";
        projects = set (types.submodule ({
          name,
          config,
          ...
        }: let
          project = config;
        in {
          options = {
            id = opt types.ints.positive "Permanent project number unique across this instance.";
            name = mkOption {
              type = types.str;
              default = name;
              description = "Project display name.";
            };
            platform = mkOption {
              type = types.nullOr types.str;
              default = null;
              description = "Project platform.";
            };
            teams = strings "Team slugs assigned to this project.";
            alerts = set (attrs value) "Project alert inputs by name, including alertRecipients.";
            keys = set (types.submodule ({config, ...}: {
              options = {
                publicKey = opt (types.strMatching "[a-f0-9]{32}") "Public ingestion UUID in lowercase hexadecimal without dashes.";
                dsn = mkOption {
                  type = types.str;
                  readOnly = true;
                  default = lib.replaceStrings ["://"] ["://${config.publicKey}@"] domain + "/${toString project.id}";
                  defaultText = lib.literalMD "The DSN derived from the origin, public key and project number.";
                  description = "Public DSN for SDK configuration.";
                };
              };
            })) "Ingestion keys by name.";
          };
        })) "Projects by slug.";
      };
    })) "Organizations managed authoritatively, by slug.";
  };
  config = lib.mkMerge [
    (lib.optionalAttrs (options ? idr.stateDirectories) {idr.stateDirectories.default = "/var/lib/private/${instance}";})
    {
      assertions = [
        {
          assertion = !lib.elem config.idr.network.namespace ["root" "physical"];
          message = "GlitchTip service ${unit} needs a private network namespace. Set idr.mesh.id or use idr.network.join outside the mesh.";
        }
        {
          assertion = lib.all (o: lib.allUnique (map lib.toLower (lib.attrNames o.members))) (lib.attrValues orgs);
          message = "GlitchTip membership emails are case insensitive.";
        }
        {
          assertion = lib.all (name:
            isSecret s.${name}
            || builtins.match ".*(_PASSWORD|_API_KEY|_SECRET_KEY|_WEBHOOK_KEY|_WEBHOOK_SECRET(_SUBSCRIPTION|_METER)?)" name
            == null
            && !(lib.elem name ["INITIAL_USER_AUTH_TOKEN" "AWS_SECRET_ACCESS_KEY" "AZURE_ACCOUNT_KEY" "CHATWOOT_IDENTITY_TOKEN" "MAILGUN_WEBHOOK_SIGNING_KEY" "POSTMARK_SERVER_TOKEN" "GLITCHTIP_LICENSE_KEY"])) (lib.attrNames s);
          message = "GlitchTip passwords, access secrets and bootstrap tokens must be secret references.";
        }
        {
          assertion = lib.all (name: !(s ? ${name}) || isSecret s.${name} || builtins.match "[^:]+://[^/]*:[^/]*@.*" s.${name} == null) ["DATABASE_URL" "EMAIL_URL" "VALKEY_URL" "REDIS_URL" "MAINTENANCE_DATABASE_URL" "READ_ONLY_DATABASE_URL"];
          message = "Give a GlitchTip URL containing credentials as a secret, or pass the password separately.";
        }
        {
          assertion = lib.all (n: !(s ? ${n})) ["SKIP_INIT" "GLITCHTIP_BOOTSTRAP_DEV" "GRANIAN_HOST" "GRANIAN_PORT" "APP_URL" "GLITCHTIP_URL"];
          message = "GlitchTip manages initialization, origin (GLITCHTIP_DOMAIN) and listener (port) directly.";
        }
        {
          assertion = parsed != null && (port == null || (lib.toIntBase10 port > 0 && lib.toIntBase10 port <= 65535)) && (ingress == [] || lib.hasPrefix "https://" domain);
          message = "GlitchTip needs an HTTP(S) origin, HTTPS for ingress.";
        }
        {
          assertion = s ? DATABASE_URL || s ? DATABASE_HOST;
          message = "Configure GlitchTip DATABASE_URL or DATABASE_HOST.";
        }
        {
          assertion = lib.allUnique (map (p: p.id) projects) && lib.allUnique (map (k: k.publicKey) keys);
          message = "GlitchTip project IDs and public keys must be unique.";
        }
        {
          assertion = lib.all (o: lib.elem "owner" (lib.attrValues o.members) && lib.all (t: lib.all (m: o.members ? ${m}) t.members) (lib.attrValues o.teams) && lib.all (p: lib.all (t: o.teams ? ${t}) p.teams) (lib.attrValues o.projects) && lib.all (m: !(m ? project) || o.projects ? ${m.project}) (lib.attrValues o.monitors)) (lib.attrValues orgs);
          message = "Every GlitchTip organization needs an owner and valid member, team and project references.";
        }
      ];
      idr.glitchtip.settings = {
        VALKEY_URL = mkDefault "";
        ENABLE_USER_REGISTRATION = mkDefault false;
        MEDIA_ROOT = mkDefault "/var/lib/${instance}";
      };
      idr.mesh = lib.mkIf mesh.enable {
        peers = lib.mkMerge (map (g: {
            ${g.id}.inbound.http = {
              proto = "tcp";
              inherit (c) port;
            };
          })
          ingress);
        rolling.enable = mkDefault (!mesh.singleton.enable);
        healthChecks.ready.http = {
          inherit (c) port;
          path = "/api/settings/";
        };
        startupCheck = lib.mkIf rolling [(lib.getExe pkgs.curl) "-q" "--globoff" "--noproxy" "*" "--silent" "--fail" "--output" "/dev/null" "http://[::1]:${toString c.port}/api/settings/"];
        declarations.glitchtip = {
          file = declaration;
          secrets = provisionSecrets;
          lease = "glitchtip";
        };
        units = ["provision"];
      };
      idr.network.units = lib.optional (!mesh.enable) "provision";
      idr.telemetry.metrics.glitchtip = lib.mkIf (lib.elem (s.ENABLE_OBSERVABILITY_API or false) [true 1 "true" "True"]) {
        format = "prometheus";
        tcp = {
          address = "::1";
          inherit (c) port;
          path = "/metrics";
        };
      };
      idr.telemetry.metrics.glitchtip-provision = {
        format = "prometheus";
        file = "/run/${instance}-apply/provision.prom";
      };
      idr.telemetry.alerts.glitchtip-provision.rules = lib.mapAttrsRecursive (_: mkDefault) {
        GlitchTipProvisionFailing = {
          expr = ''idr_glitchtip_provision_success{source="${unit}"} == 0'';
          for = "10m";
          annotations.summary = "GlitchTip ${unit} cannot apply its declaration on {{ $labels.machine }}.";
        };
        GlitchTipProvisionBehind = {
          expr = ''idr_glitchtip_provision_current{source="${unit}"} == 0'';
          for = "1h";
          annotations.summary = "GlitchTip ${unit} has a stale declaration on {{ $labels.machine }}.";
        };
      };
      idr.secrets-used = settingsSecrets ++ provisionSecrets;
      idr.secrets-restarts = targets settingsSecrets;
      idr.secrets-restarts-units.provision = targets (settingsSecrets ++ provisionSecrets);
      process.argv = ["${home}/bin/start.sh"];
      systemd.service = {
        inherit environment;
        path = [python python.pkgs.granian pkgs.coreutils systemdPackage];
        serviceConfig =
          common
          // {
            Type = lib.mkIf rolling "notify";
            NotifyAccess = lib.mkIf rolling "all";
            StateDirectory = instance;
            LoadCredential = mainCreds;
            KillMode = "mixed";
            TimeoutStartSec = "30min";
            TimeoutStopSec = "90s";
          };
      };
      systemd.services.provision = {
        inherit environment;
        wantedBy = lib.optional (!mesh.enable) "${unit}.service";
        after = ["${unit}.service"];
        bindsTo = ["${unit}.service"];
        partOf = ["${unit}.service"];
        serviceConfig =
          common
          // {
            RuntimeDirectory = "${instance}-apply";
            LoadCredential = mainCreds ++ credentials "provision" provisionSecrets;
            ExecStartPre = lib.mkIf mesh.enable (lib.escapeShellArgs ([(lib.head meshDecl.check) "seal" loaded declaration] ++ map (x: "%d/${cred "provision" provisionSecrets x}") provisionSecrets));
            ExecStart = lib.escapeShellArgs ([(lib.getExe pkg) "idr_apply" declaration] ++ lib.optionals mesh.enable (lib.init meshDecl.check ++ [loaded]));
          };
      };
    }
  ];
}
