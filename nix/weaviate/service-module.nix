top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkDefault mkOption types;
  inherit (top.idr-lib) isSecret;
  pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
  cfg = config.idr.weaviate;
  inherit (cfg) settings;
  mesh = config.idr.mesh;
  unit = config.systemd.unitName;
  instance = "weaviate-${unit}";
  state = "/var/lib/${instance}";

  render = value:
    if lib.isBool value
    then lib.boolToString value
    else lib.replaceStrings ["%"] ["%%"] (toString value);
  # Weaviate's entities/config.Enabled.
  enabled = value: !(isSecret value) && lib.elem (lib.toLower (toString value)) ["true" "1" "on" "enabled"];
  configured = field: (settings.${field} or "") != "";
  anonymous = enabled (settings.AUTHENTICATION_ANONYMOUS_ACCESS_ENABLED or false);
  staticKeys = enabled (settings.AUTHENTICATION_APIKEY_ENABLED or false);
  oidc = enabled (settings.AUTHENTICATION_OIDC_ENABLED or false);
  adminList = enabled (settings.AUTHORIZATION_ADMINLIST_ENABLED or false);
  rbac = enabled settings.AUTHORIZATION_RBAC_ENABLED || enabled (settings.AUTHORIZATION_ENABLE_RBAC or false);
  managedKeys = cfg.clients != {};
  owned =
    ["HOST" "PORT" "PERSISTENCE_DATA_PATH" "GRPC_PORT"]
    ++ lib.optionals managedKeys ["AUTHENTICATION_APIKEY_ENABLED" "AUTHENTICATION_APIKEY_ALLOWED_KEYS" "AUTHENTICATION_APIKEY_USERS"];
  conflicts = lib.filter (field: settings ? ${field}) owned;
  sensitive = field:
    builtins.match ".*_(APIKEY|API_KEY|PASSWORD|TOKEN|SECRET|SECRET_KEY)" field
    != null
    || lib.elem field ["AUTHENTICATION_APIKEY_ALLOWED_KEYS" "AWS_SECRET_ACCESS_KEY" "AZURE_STORAGE_KEY" "AZURE_STORAGE_CONNECTION_STRING"];

  clients = lib.attrValues cfg.clients;
  peers = lib.filter (client: client.meshId != null && client.psk != null) clients;
  activeKey = client:
    if client.activeKey != null
    then client.keys.${client.activeKey} or null
    else if lib.length (lib.attrNames client.keys) == 1
    then lib.head (lib.attrValues client.keys)
    else null;
  keys = lib.concatMap (client:
    map (key: {
      inherit (client) user;
      accepted = top.idr-lib.passwordOverlap key;
    }) (lib.attrValues client.keys))
  clients;
  keyGroups = pkgs.writers.writeJSON "weaviate-keys.json" (map (entry: {
      inherit (entry) user;
      count = lib.length entry.accepted;
    })
    keys);
  secretSettings = lib.filterAttrs (_: isSecret) settings;
  files = lib.filterAttrs (field: _: lib.hasSuffix "_FILE" field || field == "GOOGLE_APPLICATION_CREDENTIALS") secretSettings;
  secrets = lib.attrValues secretSettings ++ lib.concatMap (entry: entry.accepted) keys;
  start = pkgs.writers.writeNu "weaviate-start" (
    builtins.readFile ../mesh/own-address.nu
    + builtins.readFile ./cluster.nu
    + builtins.readFile ./start.nu
  );
  tcp = port: {
    proto = "tcp";
    inherit port;
  };
in {
  _class = "service";
  key = toString ./service-module.nix;
  imports = [
    (top.idr-lib.blockSecretRotation "Weaviate on ${unit} needs overlapping API keys. Use clients with generate.random or generate.password."
      ([settings.AUTHENTICATION_APIKEY_ALLOWED_KEYS or null]
        ++ lib.filter (s: !top.idr-lib.rotatingPassword s) (map (entry: lib.head entry.accepted) keys)))
    (top.idr-lib.blockSecretRotation "Weaviate on ${unit} accepts one cluster password. Coordinate its replacement with all members."
      [settings.CLUSTER_BASIC_AUTH_PASSWORD or null])
    top.self.modules.service.preset
    (lib.modules.importApply ../mesh/service-module.nix top)
    top.self.modules.service.telemetry
    (lib.modules.importApply ./client-options.nix top)
    (lib.modules.importApply ./cluster.nix top)
    (lib.modules.importApply ./provision.nix {inherit top rbac enabled;})
    (lib.modules.importApply ./telemetry.nix enabled)
    ({options, ...}: {config = lib.optionalAttrs (options ? idr.stateDirectories) {idr.stateDirectories.default = "/var/lib/private/${instance}";};})
  ];

  options.idr.weaviate = {
    package = mkOption {
      type = types.package;
      default = pkgs.weaviate;
      defaultText = lib.literalExpression "pkgs.weaviate";
      description = "Weaviate server package.";
    };
    port = mkOption {
      type = types.ints.between 1 65535;
      default = 8080;
      description = "TCP port of the HTTP API.";
    };
    grpcPort = mkOption {
      type = types.ints.between 1 65535;
      default = 50051;
      description = "TCP port of the gRPC API.";
    };
    settings = mkOption {
      type = types.lazyAttrsOf (types.oneOf [types.bool types.int types.float types.str top.idr-lib.types.settingsSecret]);
      default = {};
      example = lib.literalExpression ''
        {
          AUTHORIZATION_RBAC_ROOT_USERS = "admin";
          QUERY_DEFAULTS_LIMIT = 20;
          OPENAI_APIKEY = {sopsFile = ./vectorizer.enc.json; key = "key";};
        }
      '';
      description = ''
        Weaviate environment variables. A secret supplies the file path for
        names ending in `_FILE` and `GOOGLE_APPLICATION_CREDENTIALS`, and its
        value at startup otherwise. RBAC defaults on unless you enable
        the admin list or anonymous access. Usage reporting defaults off.
        The module sets the API ports, data path and cluster identity.
        Declaring clients also sets the static API key configuration.
      '';
    };
    clients = mkOption {
      type = types.attrsOf (types.submodule ({name, ...}: let
        client = cfg.clients.${name};
      in {
        options = {
          meshId = mkOption {
            type = types.nullOr (types.strMatching "[0-9a-f]{12}");
            default = null;
            description = "Mesh ID of the application. Omit it and psk for a client in the server's network namespace.";
          };
          psk = mkOption {
            type = types.nullOr top.idr-lib.types.secret;
            default = null;
            description = "WireGuard preshared key shared with the application.";
          };
          user = mkOption {
            type = types.strMatching "[^,\r\n]+";
            default = name;
            defaultText = lib.literalMD "The client name.";
            description = "Weaviate user authenticated by the keys.";
          };
          keys = mkOption {
            type = types.attrsOf top.idr-lib.types.secret;
            description = "API keys accepted for this user, by local name. Give each a distinct value without commas or whitespace. Rotating generated passwords and random keys also accept the prepared key and the predecessor for 48 hours after promotion.";
          };
          activeKey = mkOption {
            type = types.nullOr types.nonEmptyStr;
            default = null;
            description = "Name of the key provided to the application. Null selects the sole key.";
          };
          module = mkOption {
            type = types.deferredModule;
            readOnly = true;
            description = "Module providing idr.weaviate-client.<name> and the active API key. With meshId and psk, it also declares the mesh peer.";
          };
        };
        config.module = lib.modules.importApply ./client.nix {
          inherit name top;
          client = {
            inherit (client) meshId;
            key = activeKey client;
          };
          server = {
            inherit unit;
            inherit (config.idr.network) namespace;
            inherit (mesh) id;
            inherit (cfg) port grpcPort;
            peer = mesh.peers.${client.meshId}.module or (throw "Enable the mesh on ${unit} and set idr.weaviate.clients.${name}.psk for this mesh client.");
          };
        };
      }));
      default = {};
      description = "Applications with HTTP and gRPC access and static API keys. Grant privileges separately in Weaviate.";
    };
  };

  config = {
    assertions = [
      {
        # Weaviate binds its internal listeners to all interfaces even in standalone mode.
        assertion = !lib.elem config.idr.network.namespace ["root" "physical"];
        message = "Weaviate service ${unit} needs a private network namespace. Set idr.mesh.id on a mesh machine or idr.network.join outside the mesh.";
      }
      {
        assertion = (config.idr.dataDirs.default.path or null) != null;
        message = "Set idr.dataDirs.default.path of Weaviate service ${unit} to a persistent directory. The default machine resets its root filesystem at boot.";
      }
      {
        assertion = conflicts == [];
        message = "Weaviate service ${unit} manages these settings itself: ${lib.concatStringsSep ", " conflicts}.";
      }
      {
        assertion = lib.all (field: builtins.match "[A-Za-z_][A-Za-z0-9_]*" field != null) (lib.attrNames settings);
        message = "Use environment variable names in idr.weaviate.settings on ${unit}.";
      }
      {
        assertion = lib.all (field: !sensitive field || isSecret settings.${field}) (lib.attrNames settings);
        message = "Give Weaviate API keys, tokens, passwords and provider secrets on ${unit} as secret references.";
      }
      # With no positive selection Weaviate enables anonymous access, even
      # when AUTHENTICATION_ANONYMOUS_ACCESS_ENABLED is explicitly false.
      {
        assertion = managedKeys || anonymous || staticKeys || oidc || enabled (settings.AUTHENTICATION_DB_USERS_ENABLED or false);
        message = "Declare clients for Weaviate service ${unit} or explicitly enable authentication in settings. Without an authentication scheme Weaviate permits anonymous access.";
      }
      {
        assertion = !staticKeys || (settings ? AUTHENTICATION_APIKEY_ALLOWED_KEYS && configured "AUTHENTICATION_APIKEY_USERS");
        message = "Weaviate API key authentication on ${unit} requires AUTHENTICATION_APIKEY_ALLOWED_KEYS and AUTHENTICATION_APIKEY_USERS.";
      }
      {
        assertion =
          !oidc
          || (configured "AUTHENTICATION_OIDC_ISSUER"
            && configured "AUTHENTICATION_OIDC_USERNAME_CLAIM"
            && (configured "AUTHENTICATION_OIDC_CLIENT_ID" || enabled (settings.AUTHENTICATION_OIDC_SKIP_CLIENT_ID_CHECK or false)));
        message = "Weaviate OIDC on ${unit} requires AUTHENTICATION_OIDC_ISSUER, AUTHENTICATION_OIDC_USERNAME_CLAIM and, unless its check is disabled, AUTHENTICATION_OIDC_CLIENT_ID.";
      }
      {
        assertion = configured "GRPC_CERT_FILE" == configured "GRPC_KEY_FILE";
        message = "Set GRPC_CERT_FILE and GRPC_KEY_FILE together for Weaviate gRPC TLS on ${unit}.";
      }
      {
        assertion = !(rbac && (adminList || anonymous));
        message = "Weaviate service ${unit} cannot combine RBAC with anonymous access or the admin list.";
      }
      {
        assertion = lib.all (client: activeKey client != null) clients;
        message = "Each idr.weaviate.clients entry of ${unit} needs a key. For several keys select one with activeKey.";
      }
      {
        assertion = lib.all (client: (client.meshId == null) == (client.psk == null)) clients;
        message = "Set meshId and psk together for each mesh client of Weaviate service ${unit}.";
      }
      {
        assertion = peers == [] || (mesh.enable && lib.all (client: client.meshId != mesh.id) peers);
        message = "Weaviate service ${unit} needs an enabled mesh ID distinct from its mesh clients.";
      }
    ];

    idr.weaviate.settings = {
      DISABLE_TELEMETRY = mkDefault true;
      AUTHORIZATION_RBAC_ENABLED = mkDefault (!adminList && !anonymous);
    };
    idr.secrets-used = secrets ++ map (client: client.psk) peers;
    idr.secrets-restarts = lib.unique (map (secret: secret.restartTarget) secrets);
    idr.mesh = lib.mkIf mesh.enable {
      peers = lib.mkMerge (map (client: {
          ${client.meshId} = {
            inherit (client) psk;
            inbound = {
              weaviate = tcp cfg.port;
              weaviate-grpc = tcp cfg.grpcPort;
            };
          };
        })
        peers);
      healthChecks.ready.http = {
        inherit (cfg) port;
        path = "/v1/.well-known/ready";
      };
    };

    process.argv =
      [
        (toString start)
        (lib.getExe' cfg.package "weaviate")
        (toString cfg.port)
        (toString keyGroups)
      ]
      ++ lib.attrNames (removeAttrs secretSettings (lib.attrNames files));

    systemd.service = {
      description = "Weaviate ${unit}";
      environment =
        lib.mapAttrs (_: render) (removeAttrs settings (lib.attrNames secretSettings))
        // lib.mapAttrs (field: _: "%d/setting-${field}") files
        // {
          PERSISTENCE_DATA_PATH = state;
          GRPC_PORT = toString cfg.grpcPort;
        }
        // lib.optionalAttrs managedKeys {AUTHENTICATION_APIKEY_ENABLED = "true";};
      serviceConfig = {
        DynamicUser = true;
        StateDirectory = instance;
        WorkingDirectory = state;
        StateDirectoryMode = "0700";
        UMask = "0077";
        LoadCredential =
          lib.mapAttrsToList (field: secret: "setting-${field}:${secret.path}") secretSettings
          ++ lib.flatten (lib.imap0 (i: entry:
            lib.imap0 (j: key: "key-${toString i}-${toString j}:${key.path}") entry.accepted)
          keys);
        LimitNOFILE = mkDefault 1048576;
        TimeoutStopSec = mkDefault "2min";
        RestartSec = 5;
        RestrictAddressFamilies = ["AF_INET" "AF_INET6" "AF_NETLINK" "AF_UNIX"];
      };
    };
  };
}
