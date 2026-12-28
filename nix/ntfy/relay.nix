top: {
  config,
  options,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkIf mkOption types;
  inherit (config.idr) mesh telemetry;
  inherit (config.idr.ntfy) relay databaseFile port settings;
  inherit (systemdPackage.stdenv.hostPlatform) system;
  pkgs = top.inputs.nixpkgs.legacyPackages.${system};
  program = lib.getExe top.self.packages.${system}.idr-ntfy-relay;
  unit = config.systemd.unitName;
  runtime = "ntfy-relay-${unit}";
  active = relay.routes != {};
  metrics = "/run/${runtime}/metrics.prom";

  secret = description:
    mkOption {
      type = top.idr-lib.types.secret;
      inherit description;
    };
  optionalSecret = description:
    mkOption {
      type = types.nullOr top.idr-lib.types.secret;
      default = null;
      inherit description;
    };
  target = description: fields:
    mkOption {
      type = types.nullOr (types.submodule {options = fields;});
      default = null;
      inherit description;
    };
  text = description:
    mkOption {
      type = types.nonEmptyStr;
      inherit description;
    };
  destination = route:
    if route.matrix != null
    then {
      kind = "matrix";
      inherit (route.matrix) baseUrl roomId;
      tokenFile = route.matrix.token.path;
    }
    else if route.telegram != null
    then {
      kind = "telegram";
      inherit (route.telegram) baseUrl chatId;
      tokenFile = route.telegram.token.path;
    }
    else if route.teams == null
    then null
    else if route.teams.webhook != null
    then {
      kind = "teams";
      webhookFile = route.teams.webhook.path;
    }
    else {
      kind = "teams";
      inherit (route.teams) baseUrl;
      webhookPathFile = route.teams.webhookPath.path or null;
    };
  credentials = lib.filter (x: x != null) [relay.token databaseFile];
  # The destination adapters read the provider's token file for each send.
  tokens = lib.concatMap (route:
    lib.filter (x: x != null) [
      (route.matrix.token or null)
      (route.telegram.token or null)
      (route.teams.webhook or null)
      (route.teams.webhookPath or null)
    ]) (lib.attrValues relay.routes);
  secrets = credentials ++ tokens;
  restart = lib.unique (map (s: s.restartTarget) credentials);
  targets = lib.unique (restart ++ map (s: s.reloadTarget) tokens);
  number = toString port;
  ipv4 = ["127.0.0.1:${number}" "0.0.0.0:${number}"];
  ipv6 = ["[::1]:${number}" "[::]:${number}" ":${number}"];
  listeners = map lib.trim (lib.splitString "," settings.listen-http);
  host =
    if lib.intersectLists ipv4 listeners != []
    then "127.0.0.1"
    else "[::1]";
  routes =
    lib.mapAttrs (_: r: {
      inherit (r) topic;
      destination = destination r;
    })
    relay.routes;
  spec = pkgs.writeText "ntfy-relay.json" (builtins.toJSON {
    inherit routes;
    url = "http://${host}:${number}";
    token = relay.token.path or null;
    scope =
      if mesh.enable
      then mesh.id
      else unit;
    state = "/var/lib/${runtime}";
    database = databaseFile.path or null;
    metrics =
      if telemetry.collecting
      then metrics
      else null;
    check = lib.optionals mesh.singleton.enable mesh.declarations.ntfy-relay.check;
  });
  checked = pkgs.runCommand "ntfy-relay-checked.json" {} ''
    ${lib.optionalString (pkgs.stdenv.buildPlatform.canExecute pkgs.stdenv.hostPlatform) "${program} --check ${spec}"}
    cp ${spec} "$out"
  '';
in {
  _class = "service";
  key = toString ./relay.nix;
  options.idr.ntfy.relay = {
    token = optionalSecret "Bearer token of a local ntfy reader with access to all relayed topics. Omit for anonymous reads.";
    routes = mkOption {
      default = {};
      description = "Subscriptions forwarding a topic to a chat. The route name and topic identify a persistent delivery cursor.";
      type = types.attrsOf (types.submodule {
        options = {
          topic = mkOption {
            type = types.strMatching "[-_A-Za-z0-9]{1,64}";
            description = "Local ntfy topic to subscribe to.";
          };
          telegram = target "Telegram Bot API destination." {
            baseUrl = (text "Telegram Bot API origin or private API server base URL.") // {default = "https://api.telegram.org";};
            chatId = text "Telegram chat ID or channel username, as a string.";
            token = secret "Bot token from Telegram.";
          };
          matrix = target "Matrix room destination, using the client-server API." {
            baseUrl = text "Homeserver base URL.";
            roomId = text "ID of an unencrypted Matrix room the bot has joined.";
            token = secret "Matrix bot access token.";
          };
          teams = target "Teams Workflows destination accepting webhook POST requests." {
            baseUrl = mkOption {
              type = types.nullOr types.nonEmptyStr;
              default = null;
              description = "Webhook server origin, excluding the secret path and query.";
            };
            webhookPath = optionalSecret "Webhook path and query, including the initial slash.";
            webhook = optionalSecret "Complete Teams workflow webhook URL, instead of baseUrl and webhookPath.";
          };
        };
      });
    };
  };
  config = lib.mkMerge [
    # A candidate with obsolete routes must not forward messages to a
    # destination the current declaration has removed.
    (mkIf mesh.singleton.enable {
      idr.mesh.declarations.ntfy-relay = {
        file = pkgs.writeText "ntfy-routes.json" (builtins.toJSON routes);
        secrets = tokens;
      };
    })
    (lib.optionalAttrs (options ? idr.stateDirectories) {
      idr.stateDirectories.relay = mkIf (active && databaseFile == null) "/var/lib/private/${runtime}";
    })
    (mkIf active {
      assertions =
        [
          {
            assertion = lib.intersectLists (ipv4 ++ ipv6) listeners != [];
            message = "The ntfy relay of ${unit} needs a loopback or wildcard HTTP listener on idr.ntfy.port.";
          }
          {
            assertion = databaseFile != null || (config.idr.dataDirs.relay.path or null) != null;
            message = "Set idr.dataDirs.relay.path to persist relay positions for ntfy ${unit} on local storage.";
          }
        ]
        ++ lib.mapAttrsToList (name: r: {
          assertion =
            builtins.match "[a-zA-Z0-9_-][a-zA-Z0-9._-]{0,79}" name
            != null
            && lib.count (x: x != null) [r.telegram r.matrix r.teams] == 1
            && (r.teams
              == null
              || (
                if r.teams.webhook == null
                then r.teams.baseUrl != null && r.teams.webhookPath != null
                else r.teams.baseUrl == null && r.teams.webhookPath == null
              ));
          message = "Name ntfy relay routes on ${unit} with a short identifier and set one of telegram, teams or matrix. For teams supply baseUrl and webhookPath, or webhook. Check ${name}.";
        })
        relay.routes;
      idr.secrets-used = secrets;
      idr.secrets-restarts-units.relay = restart;
      idr.mesh.units = lib.optional mesh.enable "relay";
      idr.network.units = lib.optional (!mesh.enable) "relay";
      systemd.services.relay = {
        description = "Forward ntfy notifications from ${unit}";
        wantedBy = lib.optional (!mesh.enable) "${unit}.service";
        after = ["${unit}.service"] ++ targets;
        wants = targets;
        partOf = ["${unit}.service"];
        serviceConfig = {
          DynamicUser = true;
          RuntimeDirectory = runtime;
          StateDirectory = lib.optional (databaseFile == null) runtime;
          StateDirectoryMode = "0700";
          SupplementaryGroups = lib.unique (map (s: s.group) secrets);
          ExecStart = "${program} ${checked}";
          Restart = "on-failure";
          RestartSec = 5;
        };
      };
      idr.telemetry.metrics.ntfy-relay = mkIf telemetry.collecting {
        format = "prometheus";
        file = metrics;
      };
    })
  ];
}
