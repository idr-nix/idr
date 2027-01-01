top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkOption types;
  inherit (top.idr-lib) isSecret;
  cfg = config.idr.agentgateway-server;
  # Service modules receive no pkgs; the service manager's package tells the
  # machine's system.
  inherit (systemdPackage.stdenv.hostPlatform) system;
  pkgs = top.inputs.nixpkgs.legacyPackages.${system};

  format = import ./options.nix {
    inherit lib;
    inherit (top) idr-lib;
  } ["idr" "agentgateway-server"];

  # agentgateway's own configuration: what is not idr's.
  coraza = import ./coraza.nix {
    inherit lib;
    inherit (top) idr-lib;
    inherit (cfg.coraza) callers routes endpoints;
    settings = builtins.removeAttrs cfg ["package" "args" "drainOnStop" "threadPerCore" "oidcCookieSecret" "issued" "coraza" "htpasswd"];
    inherit (config.idr.coraza) port;
    gateway =
      if config.idr.mesh.enable
      then config.idr.mesh.id
      else unit;
  };
  native = coraza.settings;

  # Where agentgateway reads a file: the `file` of a value that may also be
  # text, the certificate, key and authority of TLS settings, and the tokens
  # for a CA or an xDS server. Everywhere else it takes text, as for the
  # session key, a database's URL or an OIDC client's secret, which the
  # supervisor writes into the configuration.
  tlsFile = path: lib.length path >= 2 && lib.elem (lib.last path) ["cert" "key" "root"] && lib.elem (lib.last (lib.init path)) ["tls" "backendTLS"];
  reads = path: path != [] && (lib.last path == "file" || tlsFile path || lib.elem path [["config" "caAuthToken"] ["config" "xdsAuthToken"]]);
  # Texts whose form agentgateway checks, with one that it accepts, and those
  # that may be any text.
  session = ["config" "session" "key"];
  databases = [["config" "database" "url"] ["config" "logging" "database" "url"]];
  free = ["apiKey" "key" "value" "clientSecret" "client_secret" "accessKeyId" "secretAccessKey" "sessionToken"];

  isObject = value: lib.isAttrs value && !(value ? outPath);
  # A reference given as `secret // {asPath = true;}` becomes a path wherever
  # it is, as for a program that agentgateway starts.
  reference = value: isObject value && isSecret (builtins.removeAttrs value ["asPath"]);
  marked = value: reference value && (value.asPath or null) == true;
  file = path: value: reads path || marked value;
  # The configuration with each secret reference replaced, and without the
  # fields that are null, which unset a default.
  walk = replace: path: value:
    if reference value
    then replace path value
    else if isObject value
    then lib.mapAttrs (field: walk replace (path ++ [field])) (lib.filterAttrs (_: inner: inner != null) value)
    else if lib.isList value
    then lib.imap0 (position: walk replace (path ++ ["[${toString position}]"])) value
    else value;
  collect = path: value:
    if reference value
    then [
      {
        secret = builtins.removeAttrs value ["asPath"];
        inherit path;
        inline = !(file path value);
      }
    ]
    else if isObject value
    then lib.concatLists (lib.mapAttrsToList (field: collect (path ++ [field])) value)
    else if lib.isList value
    then lib.concatLists (lib.imap0 (position: collect (path ++ ["[${toString position}]"])) value)
    else [];
  found = collect [] native;
  # And the one that agentgateway takes from its environment.
  references = lib.unique (map (entry: entry.secret) found ++ lib.optional (cfg.oidcCookieSecret != null) cfg.oidcCookieSecret);
  hashed = text: builtins.substring 0 16 (builtins.hashString "sha256" text);
  credential = secret: "secret-${hashed (toString secret.path)}";

  # The statistics' address. Two processes cannot both listen there, so each
  # has a socket of its own, and the supervisor serves the address.
  statsAddr =
    if (native.config.statsAddr or null) == null
    then "off"
    else native.config.statsAddr;
  forwarded = statsAddr != "off" && !(lib.hasPrefix "unix:" statsAddr);
  # Where a client in the workload's namespace reaches the statistics: the
  # address that the supervisor listens on, or loopback for a wildcard. A
  # host name other than localhost is resolved only on the machine.
  statsEndpoint = let
    parts = builtins.match "(.*):([0-9]{1,5})" statsAddr;
    host = lib.removePrefix "[" (lib.removeSuffix "]" (lib.head parts));
    port = lib.toIntBase10 (lib.last parts);
    address =
      if host == ""
      then "::1"
      else if host == "localhost"
      then "127.0.0.1"
      else top.idr-lib.listenerAddress host;
  in
    if forwarded && parts != null && address != null && port >= 1 && port <= 65535
    then {inherit address port;}
    else null;

  # What the supervisor adds: the sockets of each process, in the directory
  # that its environment names, and a backend whose name tells the
  # configuration that a process applied.
  complete = settings:
    settings
    // {
      config =
        (settings.config or {})
        // {
          adminAddr = "unix:@IDR_PROCESS@/admin";
          readinessAddr = "unix:@IDR_PROCESS@/ready";
        }
        // {
          # Also without an address for the statistics: a reload reads there
          # whether the process applied it.
          statsAddr = "unix:@IDR_PROCESS@/stats";
        };
      backends =
        (settings.backends or [])
        ++ [
          {
            name = "idr-generation-@IDR_GENERATION@";
            host = "127.0.0.1:1";
          }
        ];
    };
  # agentgateway expands variables in its file: a `$` of the configuration
  # stands for itself, and only the process's directory is a variable.
  text = settings: lib.replaceStrings ["@IDR_PROCESS@"] ["\${IDR_AGENTGATEWAY_PROCESS}"] (lib.replaceStrings ["$"] ["$$"] (builtins.toJSON settings));

  # As installed: the supervisor fills in where the secrets are, and those
  # that the configuration holds.
  installed = complete (walk (path: secret:
    if file path secret
    then "@IDR_SECRETS@/${credential secret}"
    else "@IDR_INLINE_${credential secret}@") []
  native);
  # As validated while building: a dummy of its kind for each secret, which
  # the fields that lead to it tell, where known.
  validation = import ./validation.nix {inherit pkgs lib;};
  kind = path:
    if tlsFile path
    then "certificate.pem"
    else if lib.length path >= 2 && lib.elem (lib.last (lib.init path)) ["apiKey" "key" "value" "htpasswd" "clientSecret"]
    then "secret"
    else null;
  # The text that stands for a secret that the configuration holds, where
  # one is known to fit.
  stand = path:
    if path == session
    then lib.concatStrings (lib.genList (_: "0") 64)
    else if lib.elem path databases
    then "sqlite::memory:"
    else if lib.elem (lib.last path) free
    then "dummy"
    else null;
  # A certificate, key or authority that is no secret and not in the store is
  # on the machine too, as those that the mesh issues.
  local = path: value: lib.isString value && lib.hasPrefix "/" value && !(lib.hasPrefix builtins.storeDir value) && tlsFile path;
  placed = path: value:
    if local path value
    then "${validation.dummies}/certificate.pem"
    else if isObject value
    then lib.mapAttrs (field: placed (path ++ [field])) value
    else if lib.isList value
    then map (placed (path ++ ["[]"])) value
    else value;
  dummied = placed [] (complete (walk (path: secret:
    if !(file path secret)
    then
      if stand path == null
      then "dummy"
      else stand path
    else "${validation.dummies}/${
      if kind path == null
      then "secret"
      else kind path
    }") []
  native));
  # Also uncertain: a certificate or key of the machine whose other half is
  # not, which no dummy fits, and what agentgateway fetches, as the place
  # that builds may not reach it. It fetches nothing that `config` names.
  # The machine's halves: the secrets' files and the other paths on it.
  locals = path: value:
    if local path value
    then [path]
    else if isObject value && !(reference value)
    then lib.concatLists (lib.mapAttrsToList (field: locals (path ++ [field])) value)
    else if lib.isList value
    then lib.concatLists (lib.imap0 (position: locals (path ++ ["[${toString position}]"])) value)
    else [];
  placedLocally = locals [] native;
  machine = map (entry: entry.path) (lib.filter (entry: !entry.inline) found) ++ placedLocally;
  halfAt = path: let
    other = {
      cert = "key";
      key = "cert";
    };
    field = lib.last path;
  in
    other ? ${field} && !(lib.elem (lib.init path ++ [other.${field}]) machine);
  half = entry: halfAt entry.path;
  # So does an OIDC policy that leaves its endpoints or keys to discovery, and
  # MCP authentication without keys, whose URL follows from the issuer.
  discovers = value: value ? issuer && (value ? resourceMetadata && !(value ? jwks) || value ? clientId && !(value ? authorizationEndpoint && value ? tokenEndpoint && value ? jwks));
  fetches = value:
    if isObject value
    then value ? url || discovers value || lib.any fetches (lib.attrValues value)
    else lib.isList value && lib.any fetches value;
  # A path where agentgateway takes text is one that it never opens.
  unknown = entry:
    if entry.inline
    then stand entry.path == null
    else reads entry.path && (kind entry.path == null || half entry);
  uncertain = lib.any unknown found || lib.any halfAt placedLocally || fetches (builtins.removeAttrs native ["config"]);

  environment = lib.optionalAttrs cfg.threadPerCore {THREADING_MODE = "thread_per_core";};

  files = {
    "config.json" = text installed;
    command = lib.concatLines ([(lib.getExe cfg.package)] ++ cfg.args);
    "settings.json" = builtins.toJSON {
      # What a running agentgateway cannot apply.
      startup = builtins.hashString "sha256" (builtins.toJSON {
        config = builtins.removeAttrs installed.config ["modelCatalog" "standardAttributes"];
        # A process keeps the catalog that it started with once none is set.
        catalog = installed.config ? modelCatalog;
        # Which secret the environment holds, as its content counts already.
        cookie =
          if cfg.oidcCookieSecret == null
          then null
          else credential cfg.oidcCookieSecret;
        inherit environment;
      });
      secrets =
        map (secret: let
          variable = cfg.oidcCookieSecret != null && secret == cfg.oidcCookieSecret;
        in {
          source = toString secret.path;
          name = credential secret;
          inline = lib.any (entry: entry.secret == secret && entry.inline) found;
          # One that the startup settings name, or the environment, is read
          # by a new process only.
          startup = variable || lib.any (entry: entry.secret == secret && lib.head entry.path == "config") found;
          variable =
            if variable
            then "OIDC_COOKIE_SECRET"
            else null;
        })
        references;
      stats =
        if forwarded
        then statsAddr
        else null;
      overlap = cfg.threadPerCore;
      drain = cfg.drainOnStop;
      inherit environment;
    };
  };

  # idr's systemd module names the unit. Without it, the directory of the
  # configuration data has its name, unless a service on the way has the
  # empty name.
  unit = config.systemd.unitName or (baseNameOf (dirOf config.configData."config.json".path));
  # The configuration as one store path, so that an operation reads one
  # generation even while a deployment switches to another.
  stored = lib.mapAttrs (name: pkgs.writeText (baseNameOf name)) files;
  # Building the configuration validates it.
  validated = validation.validated {
    config = pkgs.writeText "validate.json" (lib.replaceStrings ["@IDR_GENERATION@"] ["build"] (text dummied));
    inherit (stored) command;
    inherit uncertain;
    # A key of the form that agentgateway takes, for the OIDC policies.
    environment = environment // lib.optionalAttrs (cfg.oidcCookieSecret != null) {OIDC_COOKIE_SECRET = lib.concatStrings (lib.genList (_: "0") 64);};
  };
  directory = pkgs.linkFarm "idr-agentgateway-configuration" (stored
    // {coraza-load = config.idr.coraza.loader;}
    # A build for another platform cannot run agentgateway.
    // lib.optionalAttrs (pkgs.stdenv.buildPlatform.canExecute pkgs.stdenv.hostPlatform) {inherit validated;});
  # Pin the generation for all startup commands, including the privileged
  # one. Only root can change this link, even if /etc switches generations
  # while the service starts.
  startDirectory = "/run/idr/agentgateway-start/${unit}";
  runtimeDirectory = "idr-agentgateway-${unit}";
  runtime = "/run/${runtimeDirectory}";
  # The reload targets of the secrets agentgateway uses.
  targets = lib.unique (map (secret: secret.reloadTarget) references);

  supervisor = lib.getExe (pkgs.callPackage ./supervisor {});

  # Alerts on the gateway's statistics. Each names the gateway's source:
  # gateways of other services write the same metrics to the same tenant.
  alerts.IdrAgentgatewayConfigRefused = {
    expr = "agentgateway_config_synchronized{source=${builtins.toJSON unit}} == 0";
    for = "5m";
    annotations.summary = "agentgateway {{ $labels.source }} on {{ $labels.machine }} refused its configuration, or a file that it reads, and serves the previous one.";
  };
in {
  _class = "service";
  key = toString ./server.nix;
  imports = [
    (top.idr-lib.blockSecretRotation "Agentgateway on ${unit} needs the same key on all replicas to read session cookies."
      ([cfg.oidcCookieSecret] ++ map (entry: entry.secret) (lib.filter (entry: entry.path == session) found)))
    top.self.modules.service.preset
    (lib.modules.importApply ../mesh/service-module.nix top)
    top.self.modules.service.coraza
    top.self.modules.service.telemetry
    ({options, ...}: {config = lib.optionalAttrs (options ? idr.stateDirectories) {idr.stateDirectories.default = "/var/lib/private/${runtimeDirectory}";};})
  ];

  options.idr.agentgateway-server = mkOption {
    description = ''
      agentgateway's configuration, in agentgateway's own format. In `routes`,
      `tcpRoutes`, `backends`, `routeGroups`, `llm.providers`,
      `llm.virtualModels`, `mcp.targets`, a gateway's `listeners` and a route
      group's `routes`, elements with the same `name` merge, in `policies`
      those with the same `name.namespace` and `name.name`, and in
      `llm.models` those with the same `id`; other lists concatenate. A secret
      reference becomes the path of a file with the secret where agentgateway
      reads a file: in a `file` field, in the `cert`, `key` and `root` of
      `tls` and `backendTLS`, and in `config.caAuthToken` and
      `config.xdsAuthToken`. Everywhere else it becomes the secret itself, as
      in `config.session.key` or `config.database.url`, unless it is given as
      `secret // {asPath = true;}`. A change applies without a gap, also one
      to `config`, which starts a new process; without `threadPerCore`, the
      serving process exits before the new one starts.
    '';
    default = {};
    type = types.submodule {
      freeformType = types.attrsOf format.json;
      options = {
        coraza = {
          routes = mkOption {
            type = types.attrsOf top.idr-lib.types.corazaPolicy;
            default = {};
            description = "Coraza policy for every caller of a named HTTP route in routes, by its name.";
          };
          endpoints = mkOption {
            type = types.attrsOf top.idr-lib.types.corazaPolicy;
            default = {};
            description = "Coraza policy for every caller of a built-in endpoint, by its section: `llm` or `mcp`.";
          };
          callers = mkOption {
            # Check the entire declaration, including absent and explicitly
            # disabled route policies, when replicas share one identity.
            type = types.attrsOf (types.attrs // {merge = lib.mergeEqualOption;});
            internal = true;
            default = {};
            description = "Each gateway client's default Coraza policy and its route and endpoint overrides, keyed by the CIDR of its mesh service.";
          };
        };
        package = mkOption {
          type = types.package;
          default = top.self.packages.${system}.agentgateway;
          defaultText = "idr's agentgateway package";
          description = "agentgateway package to run. It is not part of the configuration.";
        };
        args = mkOption {
          type = types.listOf types.str;
          default = [];
          description = "Additional agentgateway command line arguments. They are not part of the configuration.";
        };
        drainOnStop = mkOption {
          type = types.ints.unsigned;
          default = 30;
          description = ''
            Seconds that a process which stops, or which a new one replaces,
            has to end its connections: the default of
            `config.connectionTerminationDeadline`.
          '';
        };
        issued = mkOption {
          type = types.listOf types.str;
          default = [];
          internal = true;
          description = ''
            Names that applications call this gateway by over HTTPS. The
            mesh issues the certificate `agentgateway` for them, which a
            gateway's `tls` names by
            `config.idr.mesh.tls.certificates.agentgateway`.
          '';
        };
        oidcCookieSecret = mkOption {
          type = types.nullOr top.idr-lib.types.secret;
          default = null;
          example = lib.literalExpression "config.idr.secrets.oidc-cookie";
          description = ''
            Secret with the key that protects the session cookies of
            `oidc` policies, 64 hexadecimal characters as
            `generate.random = {bytes = 32; encoding = "hex";};` produces. agentgateway takes it from its
            environment as `OIDC_COOKIE_SECRET`, and needs it for any `oidc`
            policy. A changed key starts a new process.
          '';
        };
        htpasswd = mkOption {
          type = types.attrsOf (types.submodule ({name, ...}: {
            options = {
              users = mkOption {
                type = types.attrsOf top.idr-lib.types.secret;
                description = "Users by name, each with its password hash: what `htpasswd -nB <user>` prints after the colon.";
              };
              file = mkOption {
                type = top.idr-lib.types.secret;
                readOnly = true;
                description = "The htpasswd file of the users, which the machine writes, for the `htpasswd.file` of a `basicAuth` policy.";
              };
            };
            config.file = config.idr.secrets."agentgateway-htpasswd-${name}";
          }));
          default = {};
          example = lib.literalExpression ''{ui.users.admin = config.idr.secrets.ui-admin;}'';
          description = "htpasswd files by name, which keep the user names in Nix and only the password hashes in secrets.";
        };
        threadPerCore = mkOption {
          type = types.bool;
          default = true;
          description = ''
            Whether agentgateway runs a thread with its own listeners per
            core. Only then can a new process start beside the one that
            serves, so that a change to `config` or the package applies
            without a gap for new connections, while the old process ends
            its open requests within `drainOnStop`. Otherwise the serving
            process ends its connections and exits before the new one
            starts.
          '';
        };
      };
    };
  };

  config = {
    assertions = lib.flatten [
      {
        assertion = !lib.elem config.idr.network.namespace ["root" "physical"];
        message = "agentgateway service ${unit} needs a private network namespace. Set idr.mesh.id on a mesh machine or idr.network.join outside the mesh.";
      }
      {
        assertion = lib.all (argument: !lib.hasInfix "\n" argument) cfg.args;
        message = "idr.agentgateway-server.args must not contain newlines.";
      }
      (lib.mapAttrsToList (name: file: {
          assertion = lib.all (user: builtins.match "[^:[:space:]]+" user != null) (lib.attrNames file.users);
          message = "idr.agentgateway-server.htpasswd.${name}: a user's name has no colon and no space.";
        })
        cfg.htpasswd)
      {
        assertion = !(native ? binds);
        message = "idr.agentgateway-server: use gateways, not the deprecated binds.";
      }
      {
        assertion = !(native ? config.xdsAddress || native ? config.localXdsPath);
        message = "idr.agentgateway-server takes its configuration from this option; do not set config.xdsAddress or config.localXdsPath.";
      }
      {
        # Starts and reloads read these, of each process.
        assertion = !(native ? config.adminAddr || native ? config.readinessAddr);
        message = "idr.agentgateway-server: config.adminAddr and config.readinessAddr are Unix sockets that idr sets for each process.";
      }
      {
        assertion = !(lib.hasPrefix "unix:" statsAddr);
        message = "idr.agentgateway-server.config.statsAddr must be an address with a port, or \"off\".";
      }
      {
        assertion = !(lib.hasInfix "@IDR_" (builtins.toJSON (walk (_: _: "") [] native)));
        message = "idr.agentgateway-server: the configuration must not contain the text @IDR_, which marks what idr fills in.";
      }
      {
        assertion = !(lib.any (backend: lib.hasPrefix "idr-generation-" (backend.name or "")) (lib.toList (native.backends or [])));
        message = "idr.agentgateway-server: no backend's name may start with idr-generation-, which names the backend that idr adds.";
      }
      {
        # The sockets of a process: a Unix socket's path has at most 107 bytes.
        assertion = lib.stringLength runtime <= 80;
        message = "idr.agentgateway-server: the service's name ${unit} is too long for the paths of agentgateway's sockets.";
      }
      coraza.assertions
    ];

    idr.coraza = {inherit (coraza) policies callerGroups;};

    # One certificate for the names of all applications: a gateway presents
    # one. Without an authority, the mesh's assertion tells why none is issued.
    idr.mesh.tls.certificates = lib.mkIf (cfg.issued != []) {agentgateway.names = lib.unique cfg.issued;};

    idr.telemetry = lib.mkIf (statsEndpoint != null) {
      metrics.agentgateway = {
        format = "prometheus";
        tcp = statsEndpoint;
      };
      alerts = {
        idr-agentgateway.rules = lib.mapAttrsRecursive (_: lib.mkDefault) alerts;
        idr-agentgateway-traffic = lib.mkIf config.idr.telemetry.collecting {
          rules = lib.mapAttrsRecursive (_: lib.mkDefault) (import ./alerts.nix {inherit lib unit;});
        };
      };
    };

    idr.agentgateway-server.config = {
      statsAddr = lib.mkDefault "[::]:15020";
      # The configuration is this option, which the UI cannot write.
      storage.mode = lib.mkDefault "readOnly";
      connectionTerminationDeadline = lib.mkDefault "${toString cfg.drainOnStop}s";
    };

    configData =
      lib.mapAttrs (_: source: {inherit source;}) stored
      // {
        "generation".text = "${directory}\n";
      };

    # A deployment reloads agentgateway itself when a SOPS secret it uses
    # changes, and so fails when agentgateway refuses the secret.
    idr.secrets-reloads = targets;
    idr.secrets-used = lib.optional (cfg.oidcCookieSecret != null) cfg.oidcCookieSecret ++ lib.concatMap (file: lib.attrValues file.users) (lib.attrValues cfg.htpasswd);
    idr.secrets = lib.mapAttrs' (name: file: let
      entries = lib.imap0 (index: user: {
        inherit user;
        variable = "HASH_${toString index}";
      }) (lib.attrNames file.users);
    in
      lib.nameValuePair "agentgateway-htpasswd-${name}" {
        secrets = lib.listToAttrs (map (entry: lib.nameValuePair entry.variable file.users.${entry.user}) entries);
        exec = pkgs.writers.writeNu "agentgateway-htpasswd-${name}" ''
          open ${pkgs.writeText "agentgateway-htpasswd-${name}.json" (builtins.toJSON entries)}
          | each {|entry| $"($entry.user):($env | get $entry.variable | str trim)\n" }
          | str join
        '';
      })
    cfg.htpasswd;

    process.argv = [supervisor "run"];

    # NixOS reloads a changed ExecReload or reload trigger, and restarts the
    # unit for startup changes such as its sandbox. Each reload names its
    # immutable configuration directly; all startup commands use the pin.
    systemd.service = {
      # Other runtime directories may join it in RUNTIME_DIRECTORY.
      environment.IDR_AGENTGATEWAY_RUNTIME = runtime;
      serviceConfig = {
        RuntimeDirectory = runtimeDirectory;
        RuntimeDirectoryMode = "0700";
        # For a database that `config.database.url` names there.
        StateDirectory = runtimeDirectory;
        StateDirectoryMode = "0700";
        ExecStartPre = [
          "+${supervisor} pin ${config.configData.generation.path} ${startDirectory}"
          "+${startDirectory}/coraza-load start"
          # Root reads the secrets for agentgateway's user.
          "+${supervisor} secrets ${startDirectory}"
          "${supervisor} prepare ${startDirectory}"
        ];
        ExecStartPost = ["${supervisor} started"];
        # A request keeps the processor's port from its start, although
        # agentgateway may call it only after it has received the whole body.
        ExecReload = ["+${directory}/coraza-load reload" "+${supervisor} secrets ${directory}" "${supervisor} reload ${directory}" "+${directory}/coraza-load applied --draining 15m"];
        ExecStopPost = "-+${lib.getExe' pkgs.coreutils "rm"} --force ${startDirectory}";
        # The supervisor tells its processes to end their connections.
        KillMode = "mixed";
        TimeoutStopSec = cfg.drainOnStop + 30;
        # A start or reload waits for a new process to be ready, where
        # processes do not overlap after the serving one ended its
        # connections and, for one of the other kind, up to 70 seconds for
        # its ports, and for it to apply the configuration; a reload that
        # fails waits as long again for the previous one.
        TimeoutStartSec = 2 * (cfg.drainOnStop + 70) + 240;
        AmbientCapabilities = ["CAP_NET_BIND_SERVICE"];
        # systemd's usual hard limit, to which Envoy raises its own soft limit
        # of 1024 files. agentgateway does not, and a request can take two.
        LimitNOFILE = lib.mkDefault 524288;
      };
    };
  };
}
