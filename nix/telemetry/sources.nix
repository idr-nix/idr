# What the machine's declarations amount to: its sources, its collector, the
# legs of the socket handoff between network namespaces, the metric files to
# copy, the log files to follow, the alert groups, the dashboards and the
# collector's inventory. Computed from `system.services` and `idr.telemetry` alone: the
# units defined from it are named from it, and a name that read
# `config.systemd` would recurse.
{
  lib,
  top,
}: machine: let
  cfg = machine.idr.telemetry;
  # As nixpkgs names a service's units.
  dash = before: after:
    if after == ""
    then before
    else if before == ""
    then after
    else "${before}-${after}";
  implicit = ["host" "kernel" "audit" "unattributed"];
  isTemplate = unit: builtins.match ".+@\\.[a-z]+" unit != null;
  filesDirectory = "/run/idr-telemetry/files";

  # 127.a.b.c with a in 1..254, from a hash of what it is for: every address
  # of 127/8 binds without setup, and an index would move when a source
  # comes or goes, which a deployment does not apply to a socket.
  loopback = text: let
    hash = builtins.hashString "sha256" text;
    byte = index: lib.fromHexString (builtins.substring (index * 2) 2 hash);
  in "127.${toString (1 + lib.mod (byte 0) 254)}.${toString (byte 1)}.${toString (byte 2)}";
  pullAddress = source: loopback "pull/${collector}/${source}";
  pushAddress = source: loopback "push/${collector}/${source}";
  sharedAddress = source: loopback "shared/${source}";
  hostPort = address: port:
    if top.idr-lib.isIPv6 address
    then "[${address}]:${toString port}"
    else "${address}:${toString port}";

  namespaceOf = unit:
    if unit == null
    then null
    else cfg.unitNamespaces.${unit} or null;
  isPrivate = namespace: namespace != null && (cfg.namespaces.${namespace}.private or false);

  # The collector is found from the services' flags alone: writers' units
  # depend on whether the machine collects.
  enabled = prefix: name: service: let
    source = dash prefix name;
  in
    lib.optional service.idr.telemetry.collector.enable source
    ++ lib.concatLists (lib.mapAttrsToList (enabled source) service.services);
  collectors = lib.concatLists (lib.mapAttrsToList (enabled "") machine.system.services);
  collecting = collectors != [] && !machine.boot.isContainer;
  collector =
    if collecting && lib.length collectors == 1
    then lib.head collectors
    else null;
  collectorNamespace =
    if collector == null
    then null
    else namespaceOf "${collector}.service";

  # Modular services, sub-services too, by the name of their main unit.
  collect = prefix: name: service: let
    source = dash prefix name;
    unitsOf = kind: suffix: map (unit: "${dash source unit}.${suffix}") (lib.attrNames (service.systemd.${kind} or {}));
    units = unitsOf "services" "service" ++ unitsOf "sockets" "socket" ++ unitsOf "timers" "timer" ++ unitsOf "paths" "path";
  in
    {
      ${source} = {
        telemetry = service.idr.telemetry;
        inherit units;
        unitOf = unit: "${dash source (
          if unit == null
          then ""
          else unit
        )}.service";
        # The program that pushes runs in the main unit.
        pushUnits = ["${source}.service"];
      };
    }
    // lib.concatMapAttrs (collect source) service.services;
  services = lib.concatMapAttrs (collect "") machine.system.services;
  # The units that can run a source's program: its services, but no
  # templates, whose instances run in no namespace that is known.
  programUnits = lib.filter (unit: lib.hasSuffix ".service" unit && !(isTemplate unit));
  hosts =
    lib.mapAttrs (_: source: {
      telemetry = source;
      inherit (source) units;
      unitOf = unit: unit;
      pushUnits = programUnits source.units;
    })
    (removeAttrs cfg.sources implicit);
  sources = services // hosts;

  pushNamespaces = units: lib.unique (map namespaceOf units);
  pushNamespace = units: let
    namespaces = pushNamespaces units;
  in
    if lib.length namespaces == 1
    then lib.head namespaces
    else null;
  signalsOf = telemetry: lib.filter (signal: lib.any (declaration: declaration.format == "otlp") (lib.attrValues telemetry.${signal})) ["logs" "metrics" "traces"];
  pushesProfiles = telemetry: lib.any (declaration: declaration.format == "pyroscope") (lib.attrValues telemetry.profiles);
  pushes = telemetry: signalsOf telemetry != [] || pushesProfiles telemetry;

  # Where the program of a source in a namespace sends what it pushes, by
  # the ports that it reaches the collector on there: the collector's own,
  # in its namespace, and the ports in a private and in a shared namespace.
  pushedTo = name: namespace: collectorPort: privatePort: sharedPort:
    if collector != null && namespace == collectorNamespace
    then "${pushAddress name}:${toString collectorPort}"
    else if isPrivate namespace
    then "localhost:${toString privatePort}"
    # Ports that only root binds: no other process takes the address while
    # the leg is down.
    else "${sharedAddress name}:${toString sharedPort}";
  otlpOf = name: telemetry: namespace:
    if signalsOf telemetry == []
    then null
    else {
      grpc = pushedTo name namespace 4317 telemetry.otlp.grpcPort 1017;
      http = pushedTo name namespace 4318 telemetry.otlp.httpPort 1018;
    };
  pyroscopeOf = name: telemetry: namespace:
    if pushesProfiles telemetry
    then pushedTo name namespace 4040 telemetry.pyroscope.port 1019
    else null;

  endpointsOf = source: let
    pulled = kind:
      lib.mapAttrsToList (name: declaration: let
        unit = source.unitOf declaration.tcp.unit;
      in {
        inherit kind name unit;
        inherit (declaration.tcp) address port tls;
        namespace = namespaceOf unit;
        path = declaration.tcp.path or null;
        interval = declaration.tcp.interval or null;
      })
      (lib.filterAttrs (_: declaration: declaration.tcp != null && lib.elem declaration.format ["prometheus" "pprof"]) source.telemetry.${kind});
  in
    pulled "metrics" ++ pulled "profiles";

  # A leg passes connections from a socket in one namespace to a proxy in
  # another, which connects to one destination. A deployment does not
  # replace a changed socket, so everything that it listens with is in its
  # name.
  leg = {
    kind,
    source,
    port,
    listen,
    socketNamespace,
    proxyNamespace,
    address,
    destinationPort,
    requests ? [],
    # What a push leg carries, for its description.
    carries ? null,
    before ? [],
  }: let
    # systemd-socket-proxyd splits at the last colon and passes the host
    # directly to getaddrinfo, including IPv6 literals.
    destination = "${address}:${toString destinationPort}";
    hash = builtins.hashString "sha256" (builtins.toJSON ({
        inherit collector listen socketNamespace proxyNamespace destination;
      }
      // lib.optionalAttrs (kind == "pull") {unix = true;}));
  in {
    name = "idr-telemetry-${kind}-${source}-${toString port}-${builtins.substring 0 8 hash}";
    inherit kind source listen socketNamespace proxyNamespace address destination carries before requests port;
    socketPath = "/run/idr-telemetry-pulls/${builtins.substring 0 32 hash}.sock";
  };
  # The socket identifies the source and port. The paths and TLS settings
  # can change in place by reloading the collector's scrape gateway.
  needsProxy = endpoint: endpoint.namespace != collectorNamespace || endpoint.tls != null;
  pulls = name: source: let
    groups = lib.groupBy (endpoint:
      builtins.toJSON {
        inherit (endpoint) address namespace port;
      }) (lib.filter needsProxy (endpointsOf source));
  in
    map (requests: let
      endpoint = lib.head requests;
    in
      leg {
        kind = "pull";
        source = name;
        inherit requests;
        inherit (endpoint) port address;
        listen = ["${pullAddress name}:${toString endpoint.port}"];
        socketNamespace = collectorNamespace;
        proxyNamespace = endpoint.namespace;
        destinationPort = endpoint.port;
      }) (lib.attrValues groups);
  pushLegs = name: source: let
    inherit (source) telemetry;
    namespace = pushNamespace source.pushUnits;
    private = isPrivate namespace;
    pushLeg = carries: privatePort: sharedPort: destinationPort: let
      port =
        if private
        then privatePort
        else sharedPort;
    in
      leg {
        kind = "push";
        source = name;
        inherit carries port destinationPort;
        # Never a wildcard, which would listen on the mesh address too.
        listen =
          if private
          then ["127.0.0.1:${toString port}" "[::1]:${toString port}"]
          else ["${sharedAddress name}:${toString port}"];
        socketNamespace = namespace;
        proxyNamespace = collectorNamespace;
        address = pushAddress name;
        before = programUnits source.units;
      };
  in
    lib.optionals (namespace != collectorNamespace) (
      lib.optionals (signalsOf telemetry != []) [
        (pushLeg "OTLP" telemetry.otlp.grpcPort 1017 4317)
        (pushLeg "OTLP" telemetry.otlp.httpPort 1018 4318)
      ]
      ++ lib.optional (pushesProfiles telemetry) (pushLeg "profiles" telemetry.pyroscope.port 1019 4040)
    );
  legsOf = name: source: lib.optionals (collector != null) (pulls name source ++ pushLegs name source);
  legs = lib.concatLists (lib.mapAttrsToList legsOf sources);
  pullLegs = lib.filter (leg: leg.kind == "pull") legs;
  gateway = "idr-telemetry-scrape";

  files = lib.filterAttrs (_: declared: declared != {}) (lib.mapAttrs (_: source:
    lib.mapAttrs (_: declaration: declaration.file)
    (lib.filterAttrs (_: declaration: declaration.format == "prometheus" && declaration.file != null) source.telemetry.metrics))
  sources);
  copier = "idr-telemetry-files.service";

  logFiles = lib.concatLists (lib.mapAttrsToList (source: declared:
    lib.mapAttrsToList (name: declaration: {
      inherit source name;
      inherit (declaration) file;
      before = programUnits declared.units;
    })
    (lib.filterAttrs (_: declaration: declaration.format == "text" && declaration.file != null) declared.telemetry.logs))
  sources);
  # The unit that follows each log file. It keeps its position in a state
  # directory named after it, so another file makes another unit, which
  # starts without one. The hash also tells apart names that join alike, as of
  # source a-b with declaration c and of source a with b-c.
  followers = lib.optionals collecting (map (log:
    log
    // {
      unit = "idr-telemetry-log-${log.source}-${log.name}-${builtins.substring 0 8 (builtins.hashString "sha256" (builtins.toJSON {inherit (log) source name file;}))}";
    })
  logFiles);

  # Each source's enabled alert groups with an enabled rule, in the form
  # that the rulers read, beside their tests. Machines that declare a group
  # alike render it alike, as the rulers merge the groups of every machine.
  alertsOf = declared: let
    span = value: "${toString (top.idr-lib.seconds value)}s";
    optional = name: value: lib.optionalAttrs (value != null && value != {}) {${name} = value;};
    upstream = name: group:
      {
        inherit name;
        rules = lib.mapAttrsToList (alert: rule:
          {
            inherit alert;
            inherit (rule) expr;
          }
          // optional "for" (lib.mapNullable span rule.for)
          // optional "keep_firing_for" (lib.mapNullable span rule.keep_firing_for)
          // optional "labels" rule.labels
          // optional "annotations" rule.annotations)
        (lib.filterAttrs (_: rule: rule.enable) group.rules);
      }
      // optional "interval" (lib.mapNullable span group.interval);
  in
    lib.mapAttrs (name: group: {
      inherit (group) language tests;
      group = upstream name group;
    })
    (lib.filterAttrs (_: group: group.enable && lib.any (rule: rule.enable) (lib.attrValues group.rules)) declared);
  alerts = lib.mapAttrs (_: source: alertsOf source.telemetry.alerts) sources // lib.genAttrs implicit (name: alertsOf (cfg.sources.${name}.alerts or {}));
  delivered = name: lib.mapAttrs (_: alert: removeAttrs alert ["tests"]) alerts.${name};

  # Each source's enabled dashboards, with the source of every input
  # resolved, which machines that declare them alike deliver alike.
  dashboardsOf = name: declared:
    lib.mapAttrs (_: dashboard: {
      inherit (dashboard) file folder sourceVariable;
      inputs =
        lib.mapAttrs (_: input: {
          inherit (input) signal optional label;
          source =
            if input.source == null
            then name
            else input.source;
        })
        dashboard.inputs;
    })
    (lib.filterAttrs (_: dashboard: dashboard.enable) declared);
  dashboards = lib.mapAttrs (name: source: dashboardsOf name source.telemetry.dashboards) sources // lib.genAttrs implicit (name: dashboardsOf name (cfg.sources.${name}.dashboards or {}));

  # Every unit that a source claims, its helpers, the followers of its log
  # files and the collector's own machinery included.
  claimsOf = name: source:
    source.units
    ++ cfg.helperUnits.${name} or []
    ++ map (follower: "${follower.unit}.service") (lib.filter (follower: follower.source == name) followers)
    ++ lib.optionals (name == collector) (lib.concatMap (leg: ["${leg.name}.socket" "${leg.name}.service"]) legs ++ lib.optional (pullLegs != []) "${gateway}.service" ++ lib.optional (files != {}) copier);

  sourceInventory = name: source: let
    located = endpoint:
      if !(needsProxy endpoint)
      then hostPort endpoint.address endpoint.port
      else "${pullAddress name}:${toString endpoint.port}";
    endpoints = kind: lib.listToAttrs (map (endpoint: lib.nameValuePair endpoint.name endpoint) (lib.filter (endpoint: endpoint.kind == kind) (endpointsOf source)));
    signals = signalsOf source.telemetry;
    claims = claimsOf name source;
  in {
    labels = cfg.labels // source.telemetry.labels;
    inherit (source.telemetry) journal;
    units = lib.sort lib.lessThan (lib.unique (lib.filter (unit: !(isTemplate unit)) claims));
    templates = lib.sort lib.lessThan (lib.unique (lib.filter isTemplate claims));
    otlp =
      if signals == []
      then null
      else {
        grpc = "${pushAddress name}:4317";
        http = "${pushAddress name}:4318";
        inherit signals;
      };
    pyroscope =
      if pushesProfiles source.telemetry
      then {address = "${pushAddress name}:4040";}
      else null;
    metrics =
      lib.mapAttrs (_: endpoint: {
        address = located endpoint;
        inherit (endpoint) path;
        interval = top.idr-lib.seconds endpoint.interval;
      })
      (endpoints "metrics");
    files =
      if files ? ${name}
      then "${filesDirectory}/${name}"
      else null;
    profiles = lib.mapAttrs (_: endpoint: {address = located endpoint;}) (endpoints "profiles");
    beyla =
      if source.telemetry.beyla.enable
      then {inherit (source.telemetry.beyla) instrument;}
      else null;
    alerts = delivered name;
    dashboards = dashboards.${name};
  };
  inventory = {
    machine = {
      name = machine.networking.hostName;
      inherit (cfg) labels;
    };
    inherit collector;
    sources =
      lib.mapAttrs sourceInventory sources
      // lib.genAttrs implicit (name: {
        labels = cfg.labels // cfg.sources.${name}.labels or {};
        journal.stages = cfg.sources.${name}.journal.stages or [];
        units = [];
        templates = [];
        otlp = null;
        pyroscope = null;
        metrics = {};
        files = null;
        profiles = {};
        beyla = null;
        alerts = delivered name;
        dashboards = dashboards.${name};
      });
  };

  # The sources of each address that the collector's namespace and shared
  # namespaces hold for them.
  addresses = lib.zipAttrs (lib.optionals (collector != null) (lib.concatLists (lib.mapAttrsToList (name: source: let
    kinds = map (leg: leg.kind) (legsOf name source);
  in
    map (address: {${address} = name;}) (
      lib.optional (lib.elem "pull" kinds) (pullAddress name)
      ++ lib.optional (pushes source.telemetry) (pushAddress name)
      ++ lib.optional (lib.elem "push" kinds && !(isPrivate (pushNamespace source.pushUnits))) (sharedAddress name)
    ))
  sources)));
in {
  inherit implicit collectors collecting collector collectorNamespace pullLegs gateway services hosts sources legs files filesDirectory logFiles followers alerts dashboards inventory addresses;
  inherit pullAddress namespaceOf programUnits pushNamespaces pushNamespace endpointsOf legsOf signalsOf pushes otlpOf pyroscopeOf claimsOf isPrivate;
}
