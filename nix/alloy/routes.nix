# Which sinks each source's signals go to. Labels are static, so the routes
# are resolved here, and the collector runs only what they connect.
{lib}: {
  cfg,
  inventory,
  containerJournals,
}: let
  sources =
    if inventory == null
    then {}
    else inventory.sources;
  # The signals that a sink of each kind takes.
  takes = {
    loki = ["logs"];
    mimir = ["metrics"];
    tempo = ["traces"];
    pyroscope = ["profiles"];
    otlp = ["logs" "metrics" "traces"];
  };
  signals = ["logs" "metrics" "traces" "profiles"];
  # The language of the alert groups that query a signal.
  languages = {
    logs = "logql";
    metrics = "promql";
  };
  # The kinds whose backends evaluate alert groups, by the signal that they
  # query.
  rulers = {
    loki = "logs";
    mimir = "metrics";
  };
  # A source's alert groups that query a signal.
  groupsOn = name: signal: lib.attrNames (lib.filterAttrs (_: alert: alert.language == languages.${signal} or null) sources.${name}.alerts);
  # The signals that the required inputs of dashboards query from a source,
  # its own dashboards' or another source's of the machine.
  queriedOf = name:
    lib.unique (lib.concatMap (source:
      lib.concatMap (dashboard: map (input: input.signal) (lib.filter (input: input.source == name && !input.optional) (lib.attrValues dashboard.inputs)))
      (lib.attrValues source.dashboards))
    (lib.attrValues sources));

  # A source's labels, by which a route matches it.
  effective = name:
    sources.${name}.labels
    // {
      machine = inventory.machine.name;
      source = name;
    };
  selects = route: name: signal:
    (route.from == null || lib.elem name route.from)
    && !(lib.elem name route.except)
    && lib.all (label: (effective name).${label} or null == route.match.${label}) (lib.attrNames route.match)
    && (route.signals == null || lib.elem signal route.signals);
  sinksOf = name: signal:
    lib.sort lib.lessThan (lib.unique (lib.concatMap (route:
      lib.optionals (selects route name signal)
      (lib.filter (sink: cfg.sinks ? ${sink} && lib.elem signal takes.${cfg.sinks.${sink}.kind}) route.to))
    cfg.routes));
  dropped = name: signal: lib.any (route: route.to == [] && selects route name signal) cfg.routes;

  pushed = name: let
    otlp = sources.${name}.otlp;
  in
    if otlp == null
    then []
    else otlp.signals;
  # What a source declares apart from its journal, including the signals
  # its alert groups and the dashboards query. A log file follower writes
  # into the journal.
  declared = name: let
    source = sources.${name};
  in
    lib.filter (signal:
      {
        logs = lib.elem "logs" (pushed name) || groupsOn name "logs" != [];
        metrics = source.metrics != {} || source.files != null || source.beyla != null || lib.elem "metrics" (pushed name) || groupsOn name "metrics" != [];
        traces = source.beyla != null || lib.elem "traces" (pushed name);
        profiles = source.profiles != {} || source.pyroscope != null;
      }
      .${
        signal
      }
      || lib.elem signal (queriedOf name))
    signals;
  kinds = lib.unique (lib.mapAttrsToList (_: sink: sink.kind) cfg.sinks);
  # The sources whose logs go to a sink.
  journalOf = sink: lib.filter (name: lib.elem sink (sinksOf name "logs")) (lib.attrNames sources);
  # The NixOS containers whose unit a source claims by its name.
  containersOf = name:
    lib.concatMap (unit: let
      parts = builtins.match "container@([^@]+)\\.service" unit;
      container = lib.head parts;
    in
      lib.optional (parts != null && containerJournals ? ${container}) container)
    sources.${name}.units;
in {
  inherit sources takes sinksOf pushed journalOf containersOf;

  # The sources that the machine's processes belong to, which the eBPF
  # profiler's profiles come from, and whose profiles a route takes to a
  # sink: every source but those of journal entries alone.
  profiledProcesses = lib.filter (name: !(lib.elem name ["audit" "unattributed"]) && sinksOf name "profiles" != []) (lib.attrNames sources);

  # The sources that enable Beyla and whose signal a route takes to a sink.
  instrumented = signal: lib.filter (name: sources.${name}.beyla != null && sinksOf name signal != []) (lib.attrNames sources);

  # The NixOS containers whose journal goes to a sink.
  containers = lib.unique (lib.concatMap containersOf (lib.filter (name: sinksOf name "logs" != []) (lib.attrNames sources)));

  # The labels that a loki sink's backend indexes on logs pushed with OTLP:
  # those that the collector sets on them.
  lokiLabels = sink:
    lib.sort lib.lessThan (lib.unique (["machine" "source"]
      ++ lib.concatMap (name: lib.attrNames sources.${name}.labels)
      (lib.filter (name: lib.elem "logs" (pushed name) && lib.elem sink (sinksOf name "logs")) (lib.attrNames sources))));

  # The alert groups that a sink's ruler evaluates, by source: a group
  # follows the signal that it queries, so a mimir sink takes the promql
  # groups of the sources whose metrics it gets, a loki sink the logql
  # groups of those whose logs it gets.
  alertsTo = sink: let
    signal = rulers.${cfg.sinks.${sink}.kind} or null;
  in
    lib.filterAttrs (_: groups: groups != {}) (lib.mapAttrs (name: source:
      lib.optionalAttrs (signal != null && source.alerts != {} && lib.elem sink (sinksOf name signal))
      (lib.mapAttrs (_: alert: alert.group) (lib.filterAttrs (_: alert: alert.language == languages.${signal}) source.alerts)))
    sources);

  # The sources whose signals of the sink's kind reach a sink, with those
  # signals.
  receivedBy = sink:
    lib.filterAttrs (_: signals: signals != []) (lib.mapAttrs (name: _: lib.filter (signal: lib.elem signal takes.${cfg.sinks.${sink}.kind} && lib.elem sink (sinksOf name signal)) signals) sources);

  # Signals that sources declare and no route takes anywhere, while a sink
  # that takes them exists.
  unrouted = lib.concatMap (name:
    map (signal: {
      inherit name signal;
      groups = groupsOn name signal;
    })
    (lib.filter (signal: lib.any (kind: lib.elem signal takes.${kind}) kinds && sinksOf name signal == [] && !(dropped name signal)) (declared name)))
  (lib.attrNames sources);
}
