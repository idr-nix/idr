# Grafana Alloy collects what the machine's sources declare and the routes
# send somewhere, in Alloy's own format that users can extend and override.
top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkOption types;
  cfg = config.idr.alloy;
  mesh = config.idr.mesh.enable;
  # Service modules receive no pkgs; the service manager's package tells the
  # machine's system.
  inherit (systemdPackage.stdenv.hostPlatform) system;
  pkgs = top.inputs.nixpkgs.legacyPackages.${system};

  # idr's systemd module names the unit; without it, the directory of the
  # configuration data has its name.
  unit = config.systemd.unitName or (baseNameOf (dirOf config.configData."config.alloy".path));
  # The dynamic user and the state directory, named as users are.
  instance =
    if builtins.match "[A-Za-z_][A-Za-z0-9_-]{0,30}" unit != null
    then unit
    else "alloy-${builtins.substring 0 16 (builtins.hashString "sha256" unit)}";
  storage = "/var/lib/${instance}";
  # What both `alloy run` and `alloy validate` load.
  features = ["--stability.level=${cfg.stabilityLevel}"] ++ lib.optional cfg.communityComponents "--feature.community-components.enabled";

  inventory = config.idr.telemetry.collector.inventory;
  containerJournals = config._module.args.alloyContainerJournals or {};
  routes = import ./routes.nix {inherit lib;} {inherit cfg inventory containerJournals;};
  # Whether the scrapes pass the types of their metrics on, for otlp sinks.
  typed = lib.any (sink: sink.keepMetricTypes) sinks;
  generated = import ./graph.nix {inherit lib top;} {
    inherit cfg routes inventory typed containerJournals beylaEnvironment;
    gateways = config.idr.envoy.gateways;
  };

  inherit
    (top.idr-lib.types.jsonMergedBy {
      key = _: null;
      atomTypes = [top.idr-lib.types.settingsSecret];
    })
    json
    ;
  # Generated values give way to the user's: every leaf is a default, and
  # blocks and objects merge by attribute, so a definition adds to a
  # generated component or replaces one of its values.
  defaults = value:
    if top.idr-lib.isSecret value
    then lib.mkDefault value
    else if lib.isAttrs value && value._alloy or null == "block"
    then
      value
      // {
        body =
          if lib.isList value.body
          then lib.mkDefault value.body
          else lib.mapAttrs (_: defaults) value.body;
      }
    else if lib.isAttrs value && value._alloy or null != "expr"
    then lib.mapAttrs (_: defaults) value
    else lib.mkDefault value;

  settings = {inherit (cfg) blocks components;};
  # The components name the files of the credentials of sinks, which Alloy
  # reads itself, and hold other secrets as values, which local.file reads.
  credentials = lib.concatMap (sink: lib.optional (sink.auth.basic != null) sink.auth.basic.password ++ lib.optional (sink.auth.bearer != null) sink.auth.bearer) sinks;
  secrets = lib.unique (top.idr-lib.alloy.secrets settings ++ credentials);
  rendered = pkgs.writeText "${instance}.alloy" (top.idr-lib.alloy.render settings);
  alloy = lib.getExe' cfg.package "alloy";
  # `validate` builds no pipeline, and Alloy reads the arguments of a stage,
  # such as an expression, only when it builds one. One source's mistake would
  # keep the collector from starting, so load the sources' stages alone.
  staging = lib.filter (component: component.type == "loki.process" && lib.hasPrefix "j_" component.label) generated;
  staged = lib.genAttrs (map (component: component.label) staging) (label: cfg.components."loki.process".${label});
  stages = pkgs.writeText "${instance}-stages.alloy" (top.idr-lib.alloy.render {
    blocks = {};
    components."loki.process" = lib.mapAttrs (_: process: process // {forward_to = [];}) staged;
  });
  # The generated components that hand entries to the sources' stages, and
  # those stages, where an argument of the operator's has replaced the
  # generated one. A second receiver would get the entries as they came.
  bypassing = let
    receivers = map (component: top.idr-lib.alloy.expr "loki.process.${component.label}.receiver") staging;
    hands = component: lib.any (target: lib.elem target receivers) (lib.toList (component.body.forward_to or []));
    changed = argument: component: cfg.components.${component.type}.${component.label}.${argument} != component.body.${argument};
  in
    lib.filter (component: hands component && changed "forward_to" component) generated ++ lib.filter (changed "stage.match") staging;
  configuration =
    if pkgs.stdenv.buildPlatform.canExecute pkgs.stdenv.hostPlatform
    then
      pkgs.runCommand "${instance}.alloy" {} ''
        ${alloy} validate ${lib.escapeShellArgs features} ${rendered}
        ${lib.optionalString (staged != {}) ''
          ${alloy} run ${lib.escapeShellArgs features} --disable-reporting --storage.path="$TMPDIR/alloy" \
            --server.http.listen-addr=127.0.0.1:12345 ${stages} > load.log 2>&1 &
          for attempt in $(seq 300); do
            grep -q "now listening for http traffic" load.log && break
            if ! kill -0 $! 2> /dev/null || [ "$attempt" = 300 ]; then
              cat load.log >&2
              exit 1
            fi
            sleep 0.1
          done
          kill $!
        ''}
        cp ${rendered} $out
      ''
    else rendered;
  componentIds = lib.concatLists (lib.mapAttrsToList (type: labels: map (label: "${type}.${label}") (lib.attrNames labels)) cfg.components);
  http = "http://127.0.0.1:${toString cfg.port}";
  profiler = import ./ebpf.nix {inherit lib top;} {
    inherit pkgs alloy unit;
    name = "${instance}-ebpf";
    inherit (config.configData."ebpf.alloy") path;
    inherit (cfg.ebpf) port receiverPort;
  };
  yaml = pkgs.formats.yaml {};
  # The sources that Beyla instruments, as their signals go to sinks.
  instrumented = lib.unique (routes.instrumented "traces" ++ routes.instrumented "metrics");
  # The prefix of the instance IDs that Beyla gives, drawn when the
  # collector starts, as Beyla's environment.
  beylaEnvironment = "/run/${instance}/beyla.env";
  beyla = import ./beyla.nix {inherit lib;} {
    inherit pkgs unit;
    inherit (cfg.beyla) package tracesPort metricsPort settings goMemoryLimit;
    inherit (config.configData."beyla.yaml") path;
    environmentFile = beylaEnvironment;
    instrument = lib.concatMap (name: routes.sources.${name}.beyla.instrument) instrumented;
    traces = routes.instrumented "traces" != [];
    metrics = routes.instrumented "metrics" != [];
  };

  helpers = lib.optional cfg.ebpf.active "ebpf" ++ lib.optional cfg.beyla.active "beyla";
  localHelpers = lib.optionals (!mesh) helpers;
  helper = service: lib.mkMerge [service (lib.mkIf (!mesh) {unitConfig.StopWhenUnneeded = true;})];

  sinks = lib.attrValues cfg.sinks;
  meshSinks = lib.filter (sink: mesh && sink.id != null) sinks;
  peersOf = shared: lib.mkMerge (map (sink: {${sink.id}.psk = sink.psk;}) shared);
  # Sinks in other clusters, by cluster. The collector reaches them through
  # a sub-service of its own in each, linked to it, which forwards its
  # connections.
  elsewhere = lib.groupBy (sink: sink.cluster) (lib.filter (sink: sink.cluster != null) meshSinks);
  # Where the sinks outside the mesh are, by their URLs.
  targets = lib.mapAttrs (_: sink: let
    parts = builtins.match "(https?)://(\\[[0-9A-Fa-f:.]+]|[^]@:/?#[]+)(:([0-9]+))?([/?#].*)?" sink.url;
    scheme = lib.elemAt parts 0;
    standard =
      if scheme == "https"
      then 443
      else 80;
    port = lib.elemAt parts 3;
  in {
    inherit (sink) egressGateway;
    inherit scheme standard;
    host = lib.elemAt parts 1;
    port =
      if port == null
      then standard
      else lib.toIntBase10 port;
  }) (lib.filterAttrs (_: sink: sink.url != null) cfg.sinks);
  inherit (top.idr-lib) ip portsOverlap;
  normalize = host:
    if top.idr-lib.isIPv6 host
    then ip.normalized host
    else lib.toLower host;
  reachable = target: let
    host = normalize (lib.removeSuffix "]" (lib.removePrefix "[" target.host));
    numeric = top.idr-lib.isIPv4 host || top.idr-lib.isIPv6 host;
    matches = portsOverlap {
      proto = "tcp";
      inherit (target) port;
    };
    local = dest: normalize dest.host == host && lib.any matches dest.ports;
    direct = entry:
      (entry.proto == null || (entry.proto == "tcp" && (entry.port == null || matches entry)))
      && (!numeric || lib.any (network: ip.contains network host) entry.destinations);
  in
    target.egressGateway != null || lib.any local config.idr.network.localDestinations || lib.any direct config.idr.network.effectiveUplinkRoutes;
  unreachable = lib.attrNames (lib.filterAttrs (_: target: !reachable target) targets);
  exposed = lib.attrNames (lib.filterAttrs (name: target: target.scheme == "http" && (cfg.sinks.${name}.auth.basic != null || cfg.sinks.${name}.auth.bearer != null)) targets);
  unknownGateways = lib.attrNames (lib.filterAttrs (_: sink: sink.egressGateway != null && !(config.idr.envoy.gateways ? ${sink.egressGateway})) cfg.sinks);
  # Sinks with options for the other place of their backend.
  misplaced = lib.attrNames (lib.filterAttrs (_: sink:
    if sink.id != null
    then sink.psk == null || sink.tenant == null || sink.egressGateway != null || sink.auth.basic != null || sink.auth.bearer != null
    else sink.psk != null || sink.cluster != null)
  cfg.sinks);
  routed = shared: lib.sort lib.lessThan (lib.unique (map (sink: sink.id) shared));
  # The same on every machine, so that one machine's sink module lets the
  # links of all reach the backend.
  linkId = cluster: builtins.substring 0 12 (builtins.hashString "sha256" "${config.idr.mesh.id}:${cluster}");
  prefixOf = cluster:
    if cluster == null
    then config.idr.mesh.ipv6Prefix
    else config.services."link-${cluster}".idr.mesh.ipv6Prefix;
  # The machine sets no prefix for a cluster that it does not declare.
  undeclared = lib.attrNames (lib.filterAttrs (_: sink: mesh && sink.cluster != null && prefixOf sink.cluster == null) cfg.sinks);
  homeward = lib.attrNames (lib.filterAttrs (_: sink: mesh && sink.cluster != null && sink.cluster == config.idr.mesh.cluster) cfg.sinks);
  byId = lib.groupBy (sink: sink.id) (lib.filter (sink: sink.id != null) (lib.mapAttrsToList (name: sink: sink // {inherit name;}) cfg.sinks));
  # Sinks of one backend, which must agree on what they share. The
  # collector reaches a sink as <id>.mesh, whatever its cluster.
  disagreeing = lib.filterAttrs (_: shared: let
    first = lib.head shared;
    common = sink: {
      inherit (sink) kind cluster;
      psk =
        if sink.psk == null
        then null
        else removeAttrs sink.psk ["recipientMachines"];
    };
  in
    lib.any (sink: common sink != common first) shared)
  byId;
  unknownSinks = lib.unique (lib.filter (name: !(cfg.sinks ? ${name})) (lib.concatMap (route: route.to) cfg.routes));
  # Routes whose sinks take none of the route's signals.
  mismatched = lib.concatMap (route:
    lib.optionals (route.signals != null && route.signals != []) (map (name: {
      inherit name;
      inherit (route) signals;
      inherit (cfg.sinks.${name}) kind;
    }) (lib.filter (name: cfg.sinks ? ${name} && !(lib.any (signal: lib.elem signal route.signals) routes.takes.${cfg.sinks.${name}.kind})) route.to)))
  cfg.routes;
  shortBuffers = lib.attrNames (lib.filterAttrs (_: sink: top.idr-lib.seconds sink.buffer < 60) cfg.sinks);
  emptyQueues = lib.attrNames (lib.filterAttrs (_: sink: top.idr-lib.bytes sink.queueSize == 0) cfg.sinks);
  untyped = lib.attrNames (lib.filterAttrs (_: sink: sink.keepMetricTypes && sink.kind != "otlp") cfg.sinks);
  ownId = lib.attrNames (lib.filterAttrs (_: sink: mesh && sink.id == config.idr.mesh.id) cfg.sinks);
  # Components whose names coincide once the labels keep only letters,
  # digits and _.
  collisions = lib.filterAttrs (_: same: lib.length same > 1) (lib.groupBy (component: "${component.type}.${component.label}") generated);

  # The series of the collectors of this name: a collector of another name in
  # the same tenant has a group of its own.
  own = "source=${builtins.toJSON unit}";
  # A counter that appears with its first increment, which increase() does
  # not count.
  increased = metric: "(increase(${metric}{${own}}[10m]) > 0 or (${metric}{${own}} > 0 unless ${metric}{${own}} offset 10m))";
  otlpCounters = kind: lib.concatMapStringsSep " or " (signal: increased "otelcol_exporter_${kind}_failed_${signal}_total") ["spans" "log_records" "metric_points"];
  alerts = {
    IdrAlloyBeylaFrequentlyRestarted = let
      counter = ''node_systemd_service_restart_total{${own},endpoint="beyla-systemd"}'';
    in {
      expr = "${counter} - min_over_time(${counter}[15m]) >= 2";
      annotations.summary = "systemd restarted Beyla on {{ $labels.machine }} at least twice in 15 minutes.";
    };
    IdrAlloyComponentUnhealthy = {
      expr = ''alloy_component_controller_running_components{${own}, health_type!="healthy"} > 0'';
      for = "10m";
      annotations.summary = "Components of the collector on {{ $labels.machine }} are {{ $labels.health_type }}.";
    };
    IdrAlloyConfigLoadFailed = {
      expr = "alloy_config_last_load_successful{${own}} == 0";
      for = "5m";
      annotations.summary = "The collector on {{ $labels.machine }} refused its configuration and runs a previous one.";
    };
    IdrAlloyLogsDropped = {
      expr = "increase(loki_write_dropped_entries_total{${own}}[10m]) > 0";
      annotations.summary = "The collector on {{ $labels.machine }} dropped logs for {{ $labels.host }}: {{ $labels.reason }}.";
    };
    IdrAlloyLogsRetried = {
      expr = "increase(loki_write_batch_retries_total{${own}}[5m]) > 0";
      for = "30m";
      annotations.summary = "{{ $labels.host }} does not take the logs of the collector on {{ $labels.machine }}.";
    };
    # Every entry of the journal that a reader passes is a line or, when
    # its source goes elsewhere, a parsing error, and the mesh's metrics add
    # entries every 30 seconds on a machine that collects. The reader of a
    # container that writes nothing reads nothing.
    IdrAlloyJournalStalled = let
      machineReaders = ''${own}, component_id!~"loki[.]source[.]journal[.]c_.+"'';
    in {
      expr = "sum by (machine, source, component_id) (increase(loki_source_journal_target_lines_total{${machineReaders}}[15m]) or increase(loki_source_journal_target_parsing_errors_total{${machineReaders}}[15m])) == 0";
      for = "15m";
      annotations.summary = "{{ $labels.component_id }} on {{ $labels.machine }} reads nothing from the journal.";
    };
    IdrAlloyMetricsRefused = {
      expr = "increase(prometheus_remote_storage_samples_failed_total{${own}}[10m]) > 0 or increase(prometheus_remote_storage_histograms_failed_total{${own}}[10m]) > 0";
      annotations.summary = "{{ $labels.url }} refused metrics of the collector on {{ $labels.machine }}.";
    };
    IdrAlloyQueueFull = {
      expr = otlpCounters "enqueue";
      annotations.summary = "The queue of {{ $labels.component_id }} on {{ $labels.machine }} is full, and the collector drops new data.";
    };
    IdrAlloyOtlpRefused = {
      expr = otlpCounters "send";
      annotations.summary = "The sink of {{ $labels.component_id }} on {{ $labels.machine }} refused data for good.";
    };
    # The pull endpoints of every source in the tenant, but of a mesh
    # workload only where its unit runs, not on a standby machine.
    IdrAlloyTargetDown = {
      expr = ''up{endpoint!="files"} == 0 unless on (machine, source) label_replace(idr_mesh_workload_active == 0, "source", "$1", "workload", "(.+)")'';
      for = "5m";
      annotations.summary = "The collector on {{ $labels.machine }} cannot pull {{ $labels.endpoint }} of {{ $labels.source }}.";
    };
  };

  # Sinks that get the collector's group without the mesh's metrics, by which
  # IdrAlloyTargetDown leaves out the standbys of mesh workloads.
  standbysUnseen = let
    group = config.idr.telemetry.alerts.idr-alloy;
    # Only a backend on the mesh gets the group, from the sink's module.
    ruled = name: cfg.sinks.${name}.kind == "mimir" && cfg.sinks.${name}.id != null;
  in
    lib.optionals (group.enable && group.rules.IdrAlloyTargetDown.enable && routes.sources ? idr-mesh)
    (lib.subtractLists (routes.sinksOf "idr-mesh" "metrics") (lib.filter ruled (routes.sinksOf inventory.collector "metrics")));

  sinkModule = import ./sink.nix {inherit top lib;} {
    meshId =
      if mesh
      then config.idr.mesh.id
      else null;
    collector = unit;
    inherit linkId prefixOf;
    machine =
      if inventory == null
      then "a machine that does not collect"
      else inventory.machine.name;
    inherit (routes) lokiLabels alertsTo receivedBy;
  };
  route = types.submodule {
    options = {
      from = mkOption {
        type = types.nullOr (types.listOf types.str);
        default = null;
        example = ["orders" "billing"];
        description = "Sources that the route takes, by name: every source when null, none when empty. A name that no source of the machine has is no error, as a role sets the routes of every machine.";
      };
      except = mkOption {
        type = types.listOf types.str;
        default = [];
        example = ["unattributed"];
        description = "Sources that the route leaves out, by name.";
      };
      match = mkOption {
        type = types.attrsOf types.str;
        default = {};
        example = {team = "shop";};
        description = "Labels that a source must have, with these values, for the route to take it: the machine's and the source's `idr.telemetry.labels`, `machine` and `source`.";
      };
      signals = mkOption {
        type = types.nullOr (types.listOf (types.enum ["logs" "metrics" "traces" "profiles"]));
        default = null;
        example = ["logs"];
        description = "Signals that the route takes: every signal when null, none when empty. Logs are the journal of the source's units and the logs that its programs push.";
      };
      to = mkOption {
        # Without a value of its own: a route that drops what it takes says so.
        type = types.listOf types.str // {emptyValue = {};};
        example = ["loki-alpha"];
        description = "Sinks, by name in `idr.alloy.sinks`, that receive what the route takes, each the signals of its kind. Empty, the route drops what it takes on purpose.";
      };
    };
  };
in {
  _class = "service";
  key = toString ./service-module.nix;
  imports = [
    top.self.modules.service.preset
    top.self.modules.service.telemetry
    top.self.modules.service.envoy-gateways
    ({options, ...}: {config = lib.optionalAttrs (options ? idr.stateDirectories) {idr.stateDirectories.default = "/var/lib/private/${instance}";};})
  ];

  # A gateway that sinks go through grants their hosts to its forward proxy.
  # Defined within each entry rather than under the names that the sinks
  # give, so that a name without an entry creates none and meets the
  # assertion.
  options.idr.envoy.gateways = mkOption {
    type = types.attrsOf (types.submodule ({name, ...}: let
      through = lib.filter (target: target.egressGateway == name) (lib.attrValues targets);
    in {
      config.egress = lib.mkIf (through != []) {
        listeners = lib.mkDefault [];
        forwardProxy = {
          hostnames = lib.unique (map (target: target.host) through);
          allowHttp = lib.mkIf (lib.any (target: target.scheme == "http") through) true;
          ports = lib.unique (map (target: target.port) (lib.filter (target: target.port != target.standard) through));
        };
      };
    }));
  };

  options.idr.alloy = {
    package = mkOption {
      type = types.package;
      default = pkgs.grafana-alloy;
      defaultText = lib.literalExpression "pkgs.grafana-alloy";
      description = "Grafana Alloy package to run, by default the one of idr's nixpkgs.";
    };
    port = mkOption {
      type = types.port;
      default = 9099;
      description = "TCP port of Alloy's HTTP server, on 127.0.0.1 in the collector's network namespace: its UI, its own metrics, health and readiness.";
    };
    stabilityLevel = mkOption {
      type = types.enum ["generally-available" "public-preview" "experimental"];
      default = "public-preview";
      description = "Least stability of the components and features that Alloy loads. The queues of `loki`, `tempo` and `otlp` sinks are of `public-preview`; a sink's `keepMetricTypes` needs `experimental`.";
    };
    communityComponents = mkOption {
      type = types.bool;
      default = false;
      description = "Whether Alloy loads the components that its community maintains.";
    };
    ebpf = {
      enable = mkOption {
        type = types.bool;
        default = true;
        example = false;
        description = ''
          Whether the collector profiles the CPU use of every process of the
          machine with eBPF, while a route takes the profiles of a source to
          a `pyroscope` sink, on x86_64 and aarch64. The profiler is a second
          Alloy, the unit `<collector>-ebpf`, which runs as root with the
          capabilities to load eBPF programs and to read the memory and
          files of every process; upstream states an overhead of up to 1 %
          of the CPUs and 250 MB of memory. It reads the kernel's symbols, so
          the machine's `kernel.kptr_restrict` must be below 2.
        '';
      };
      port = mkOption {
        type = types.port;
        default = 9098;
        description = "TCP port of the eBPF profiler's HTTP server, on 127.0.0.1 in the collector's network namespace: its UI, its own metrics, health and readiness.";
      };
      receiverPort = mkOption {
        type = types.port;
        default = 9097;
        description = "TCP port on 127.0.0.1 in the collector's network namespace where the collector receives the profiles of the eBPF profiler.";
      };
      active = mkOption {
        type = types.bool;
        readOnly = true;
        internal = true;
        default = cfg.ebpf.enable && config.idr.telemetry.collecting && lib.elem system ["x86_64-linux" "aarch64-linux"] && routes.profiledProcesses != [];
        defaultText = lib.literalMD "`enable`, on a machine that collects, on x86_64 or aarch64, while a route takes the profiles of a source to a `pyroscope` sink";
        description = "Whether the eBPF profiler runs.";
      };
    };
    beyla = {
      package = mkOption {
        type = types.package;
        default = pkgs.callPackage ./beyla-package.nix {};
        defaultText = lib.literalMD "the release of Beyla that nixpkgs' `grafana-alloy` embeds";
        description = "Grafana Beyla, which the collector runs for the sources that enable it in `idr.telemetry.beyla`.";
      };
      settings = mkOption {
        type = yaml.type;
        default = {};
        example = {
          metrics.features = ["application" "application_service_graph"];
          otel_traces_export.sampler = {
            name = "traceidratio";
            arg = "0.1";
          };
        };
        description = ''
          Beyla's [configuration](https://grafana.com/docs/beyla/latest/configure/options/),
          for every source of the machine. The sources select the processes,
          in `discovery.instrument`; where Beyla sends and serves what it
          records, and the instance ID, are the collector's. By default,
          Beyla reads the `traceparent` of the requests that a process
          serves, as `ebpf.track_request_headers`, also traces processes
          that send OTLP themselves, and sizes its eBPF maps for 7,500
          concurrent requests, as `ebpf.maps_config.global_scale_factor =
          -2`; each step up doubles the maps and their memory. A change
          restarts the unit `<collector>-beyla`.
        '';
      };
      goMemoryLimit = mkOption {
        type = types.nullOr types.str;
        default = null;
        example = "100MiB";
        description = "Beyla's `GOMEMLIMIT`, the soft limit of the memory that its Go runtime holds; nearing it, Go collects garbage more often.";
      };
      tracesPort = mkOption {
        type = types.port;
        default = 9095;
        description = "TCP port on 127.0.0.1 in the collector's network namespace where the collector receives Beyla's spans.";
      };
      metricsPort = mkOption {
        type = types.port;
        default = 9094;
        description = "TCP port in the collector's network namespace where Beyla serves its metrics to the collector, on loopback.";
      };
      active = mkOption {
        type = types.bool;
        readOnly = true;
        internal = true;
        default = config.idr.telemetry.collecting && lib.elem system ["x86_64-linux" "aarch64-linux"] && instrumented != [];
        defaultText = lib.literalMD "on a machine that collects, on x86_64 or aarch64, while a route takes the traces or metrics of a source that enables Beyla to a sink";
        description = "Whether Beyla runs.";
      };
    };
    sinks = mkOption {
      type = types.attrsOf (types.submodule sinkModule);
      default = {};
      description = "Backends that the collector sends to, on the mesh or outside it, by names of your choice, each for the signals of its kind and one tenant.";
    };
    routes = mkOption {
      type = types.listOf route;
      default = [];
      description = ''
        Which sources send which signals to which sinks. A source's signal
        goes to every sink whose kind takes it that a route takes it to.
        A signal that a source declares in `idr.telemetry`, or that one of
        its alert groups queries, and for which a sink that takes it exists,
        must reach one, or be dropped by a route whose `to` is empty.
      '';
    };
    components = mkOption {
      type = types.attrsOf (types.attrsOf json);
      default = {};
      example = lib.literalExpression ''
        {
          "prometheus.remote_write".''${config.idr.alloy.sinks.metrics.destinationLabel}.endpoint = top.idr-lib.alloy.block {
            write_relabel_config = top.idr-lib.alloy.block {
              source_labels = ["__name__"];
              regex = "go_gc_.*";
              action = "drop";
            };
          };
        }
      '';
      description = ''
        Alloy's components, by type and label, with their arguments and
        blocks as `top.idr-lib.alloy` writes them. The collector's own
        components are defined here too, as defaults: a definition under
        their labels adds arguments and blocks that they do not have, or
        replaces a value. A list replaces the generated one whole: a list
        of receivers, which places a component of your own between two of
        them, but also the `rule` blocks of a relabel component, which set
        a source's identity labels and attribute the journal to sources.
        Labels are `k_<sink>` for the components of a
        sink, `j_<sink>` for the stages that the machine's sources declare
        for their journal, `s_<source>` for those of a source and `s_<source>__<name>`
        for those of a declaration, with every character other than a
        letter, digit or `_` replaced by `_`. A secret in place of a value
        is read on the machine.
      '';
    };
    blocks = mkOption {
      type = types.attrsOf json;
      default = {};
      example = {logging.level = "warn";};
      description = "Alloy's blocks without a label, such as `logging`, by name, with their arguments.";
    };
  };

  config = {
    idr.alloy.components = lib.mkMerge (map (component: {${component.type}.${component.label} = lib.mapAttrs (_: defaults) component.body;}) generated);
    idr.alloy.beyla.settings = lib.mapAttrsRecursive (_: lib.mkDefault) {
      # A process that sends spans itself need not trace its requests.
      discovery.exclude_otel_instrumented_services = false;
      ebpf = {
        track_request_headers = true;
        maps_config.global_scale_factor = -2;
      };
      # Beyla takes an empty one as this, with a warning.
      prometheus_export.exemplar_filter = "always_off";
    };

    # Both profilers need host process and kernel visibility.
    idr.preset.units.ebpf.enable = false;
    idr.preset.units.beyla.enable = false;
    idr.telemetry.collector.enable = true;
    idr.telemetry.alerts.idr-alloy.rules = lib.mapAttrsRecursive (_: lib.mkDefault) alerts;

    # In the collector's network namespace, where it reaches the collector
    # on loopback, which no other process can. Whether it exists depends on
    # the names and labels of the inventory's sources, never on their units,
    # which list it.
    idr.mesh.units = lib.optionals mesh helpers;
    idr.network.units = localHelpers;
    systemd.service.wants = map (name: "${unit}-${name}.service") localHelpers;
    # Beyla's socket filter needs a packet socket. Its other capabilities
    # already reach every process of the machine.
    idr.network.keepCapabilities.services = lib.mkIf cfg.beyla.active {beyla = ["CAP_NET_RAW"];};
    systemd.services = lib.mkMerge [
      (lib.mkIf cfg.ebpf.active {ebpf = helper profiler.service;})
      (lib.mkIf cfg.beyla.active {beyla = helper beyla.service;})
    ];
    idr.mesh.peers = lib.mkMerge ([(peersOf (lib.filter (sink: sink.cluster == null) meshSinks))]
      ++ lib.mapAttrsToList (cluster: shared: {
        ${linkId cluster} = {
          etcd = cluster;
          routes = routed shared;
        };
      })
      elsewhere);

    services = lib.mapAttrs' (cluster: shared:
      lib.nameValuePair "link-${cluster}" {
        imports = [top.self.modules.service.preset top.self.modules.service.mesh];
        idr.mesh = {
          id = linkId cluster;
          etcd = cluster;
          peers = lib.mkMerge [
            {
              ${config.idr.mesh.id} = {
                etcd = config.idr.mesh.cluster;
                routes = routed shared;
              };
            }
            (peersOf shared)
          ];
        };
        systemd.service = {
          description = "Link of the telemetry collector ${unit} to the mesh cluster ${cluster}";
          serviceConfig = {
            ProcSubset = "pid";
            RestrictAddressFamilies = "none";
            SystemCallFilter = ["@system-service" "~@privileged" "~@resources"];
          };
        };
      })
    elsewhere;

    assertions = [
      {
        assertion = inventory != null;
        message = "idr.alloy of service ${unit} collects nothing: the machine must import idr's NixOS module telemetry and run no other collector, and the collector does not run in a container.";
      }
      {
        assertion = mesh || lib.all (sink: sink.id == null && sink.egressGateway == null) sinks;
        message = "idr.alloy.sinks of service ${unit}: sinks with id or egressGateway need the mesh. Outside it, use url and a local network link.";
      }
      {
        assertion = unknownSinks == [];
        message = "idr.alloy.routes of service ${unit} send to sinks that idr.alloy.sinks does not declare: ${lib.concatStringsSep ", " unknownSinks}.";
      }
      {
        assertion = mismatched == [];
        message = "idr.alloy.routes of service ${unit}: a sink takes only the signals of its kind, but ${lib.concatMapStringsSep "; " (entry: "${entry.name}, of kind ${entry.kind}, is sent ${lib.concatStringsSep " and " entry.signals}") mismatched}.";
      }
      {
        assertion = lib.all (sink: (sink.id == null) != (sink.url == null)) sinks;
        message = "idr.alloy.sinks of service ${unit}: set either id, for a backend on the mesh, or url, for one outside it: ${lib.concatStringsSep ", " (lib.attrNames (lib.filterAttrs (_: sink: (sink.id == null) == (sink.url == null)) cfg.sinks))}.";
      }
      {
        assertion = misplaced == [];
        message = "idr.alloy.sinks of service ${unit}: a sink with id needs psk and tenant, and takes no egressGateway or auth, which are for a sink with url; one with url takes no psk or cluster: ${lib.concatStringsSep ", " misplaced}.";
      }
      {
        assertion = lib.all (sink: sink.auth.basic == null || sink.auth.bearer == null) sinks;
        message = "idr.alloy.sinks of service ${unit}: auth takes basic or bearer, not both: ${lib.concatStringsSep ", " (lib.attrNames (lib.filterAttrs (_: sink: sink.auth.basic != null && sink.auth.bearer != null) cfg.sinks))}.";
      }
      {
        assertion = exposed == [];
        message = "idr.alloy.sinks of service ${unit}: auth needs a url with https, as over http the credentials cross the internet unencrypted: ${lib.concatStringsSep ", " exposed}.";
      }
      {
        assertion = unknownGateways == [];
        message = "idr.alloy.sinks of service ${unit}: egressGateway must name an entry of the service's idr.envoy.gateways: ${lib.concatMapStringsSep ", " (name: "${name} names ${cfg.sinks.${name}.egressGateway}") unknownGateways}.";
      }
      {
        assertion = unreachable == [];
        message = "idr.alloy.sinks of service ${unit}: ${lib.concatMapStringsSep "; " (name: "${name} reaches its url directly, which needs a route in idr.network.links.physical.routes for TCP port ${toString targets.${name}.port}") unreachable}. Or send it through an egress gateway, with egressGateway.";
      }
      {
        assertion = routes.unrouted == [];
        message = "idr.alloy.routes of service ${unit}: ${lib.concatMapStringsSep "; " (entry: "source ${entry.name} declares ${entry.signal}${lib.optionalString (entry.groups != []) " or alert groups on them (${lib.concatStringsSep ", " entry.groups})"}, which reaches no sink") routes.unrouted}. Route each to a sink of its kind, or drop it on purpose with a route whose `to` is [].";
      }
      {
        assertion = standbysUnseen == [];
        message = "idr.alloy.routes of service ${unit}: IdrAlloyTargetDown tells the standby of a mesh workload, whose endpoints do not answer, by the metrics of the source idr-mesh, which must reach the sinks of the collector's own: ${lib.concatStringsSep ", " standbysUnseen}. Route them there, or disable the alert in idr.telemetry.alerts.idr-alloy.";
      }
      {
        assertion = disagreeing == {};
        message = "idr.alloy.sinks of service ${unit}: sinks with one mesh ID must share kind, psk and cluster, but ${lib.concatStringsSep "; " (lib.mapAttrsToList (id: shared: "${lib.concatMapStringsSep " and " (sink: sink.name) shared} differ for ${id}") disagreeing)}.";
      }
      {
        assertion = undeclared == [];
        message = "idr.alloy.sinks of service ${unit}: cluster must name a cluster of the machine's idr.mesh.etcd: ${lib.concatStringsSep ", " undeclared}.";
      }
      {
        assertion = homeward == [];
        message = "idr.alloy.sinks of service ${unit}: cluster must be null for a sink in the collector's own cluster, ${toString config.idr.mesh.cluster}: ${lib.concatStringsSep ", " homeward}.";
      }
      {
        assertion = ownId == [];
        message = "idr.alloy.sinks of service ${unit}: ${lib.concatStringsSep ", " ownId} must name another mesh service than the collector's own.";
      }
      {
        assertion = shortBuffers == [];
        message = "idr.alloy.sinks of service ${unit}: buffer must be at least 1m: ${lib.concatStringsSep ", " shortBuffers}.";
      }
      {
        assertion = emptyQueues == [];
        message = "idr.alloy.sinks of service ${unit}: queueSize must not be 0: ${lib.concatStringsSep ", " emptyQueues}.";
      }
      {
        assertion = untyped == [];
        message = "idr.alloy.sinks of service ${unit}: keepMetricTypes is for sinks of kind otlp, as the others take scraped metrics as Prometheus does: ${lib.concatStringsSep ", " untyped}.";
      }
      {
        assertion = !typed || cfg.stabilityLevel == "experimental";
        message = "idr.alloy of service ${unit}: keepMetricTypes of ${lib.concatStringsSep ", " (lib.attrNames (lib.filterAttrs (_: sink: sink.keepMetricTypes) cfg.sinks))} needs idr.alloy.stabilityLevel = \"experimental\", as Alloy's honor_metadata, which passes the types of scraped metrics on, is experimental.";
      }
      {
        assertion = lib.allUnique ([cfg.port]
          ++ lib.optionals cfg.ebpf.active [cfg.ebpf.port cfg.ebpf.receiverPort]
          ++ lib.optionals cfg.beyla.active [cfg.beyla.tracesPort cfg.beyla.metricsPort]);
        message = "idr.alloy of service ${unit}: port, and the ports of ebpf and of beyla while they run, must differ, as all listen on 127.0.0.1 in the collector's namespace.";
      }
      {
        assertion = routes.instrumented "metrics" == [] || !cfg.beyla.active || cfg.stabilityLevel != "generally-available";
        message = "idr.alloy of service ${unit}: Beyla's metrics of ${lib.concatStringsSep ", " (routes.instrumented "metrics")} need idr.alloy.stabilityLevel = \"public-preview\" or \"experimental\", as Alloy's prometheus.enrich, which gives them the units of their processes, is of public preview.";
      }
      {
        assertion = bypassing == [];
        message = "idr.alloy.components of service ${unit}: ${lib.concatMapStringsSep ", " (component: "${component.type}.${component.label}") bypassing} must keep the generated forward_to and stage.match: the sources' journal stages, such as redactions, apply in loki.process.j_<sink>. Put a component of your own after it, in that component's forward_to.";
      }
      {
        assertion = collisions == {};
        message = "idr.alloy of service ${unit}: component labels keep only letters, digits and _, so these components would have one name, which also names their state: ${lib.concatStringsSep "; " (lib.mapAttrsToList (id: same: "${id} of ${lib.concatMapStringsSep " and " (component: component.origin) same}") collisions)}. Rename a source, sink or declaration.";
      }
    ];

    configData = lib.mkMerge [
      {
        "config.alloy".source = configuration;
        "components.json".text = builtins.toJSON componentIds;
      }
      (lib.mkIf cfg.ebpf.active {"ebpf.alloy".source = profiler.configuration;})
      (lib.mkIf cfg.beyla.active {"beyla.yaml".source = beyla.configuration;})
    ];

    process.argv =
      [
        alloy
        "run"
        config.configData."config.alloy".path
        "--storage.path=${storage}"
        "--server.http.listen-addr=127.0.0.1:${toString cfg.port}"
        "--disable-reporting"
      ]
      ++ features;

    idr.secrets-used = secrets;
    idr.secrets-reloads = lib.unique (map (secret: secret.reloadTarget) secrets);

    systemd.service = {
      description = "Telemetry collector ${unit}";
      # The configuration is at a stable path, so a deployment that changes
      # it reloads Alloy, which keeps the queues of unchanged components.
      reloadTriggers = [configuration];
      # Alloy loads the authorities that it trusts at its start only, and a
      # scrape takes honor_metadata when it starts.
      restartTriggers = lib.attrNames (lib.filterAttrs (_: peer: peer.trust != []) config.idr.mesh.peers) ++ lib.optional typed "honor_metadata";
      serviceConfig = {
        Type = "exec";
        User = instance;
        StateDirectory = instance;
        StateDirectoryMode = "0700";
        SupplementaryGroups = lib.unique (["systemd-journal"] ++ lib.optional config.idr.telemetry.collecting "idr-telemetry" ++ map (secret: secret.group) secrets);
        ExecStartPre =
          ["${pkgs.writers.writeNu "idr-alloy-prune" (builtins.readFile ./prune.nu)} ${storage} ${config.configData."components.json".path}"]
          # Beyla's unit restarts with the collector and takes the new one.
          ++ lib.optional cfg.beyla.active "${pkgs.writers.writeNu "idr-alloy-beyla-prefix" "random chars --length 32 | $'BEYLA_HOSTNAME=($in)' | save --force ${beylaEnvironment}"}";
        RuntimeDirectory = lib.mkIf cfg.beyla.active instance;
        RuntimeDirectoryMode = lib.mkIf cfg.beyla.active "0700";
        # Started once Alloy has loaded its configuration, which waits for
        # the replay of the write-ahead logs; failed once it has gone. A time
        # limit would kill a long replay and start it over.
        ExecStartPost = top.idr-lib.waitForHttp pkgs "Alloy" "${http}/-/ready";
        TimeoutStartSec = "infinity";
        ExecReload = top.idr-lib.reloadHttp pkgs "Alloy" "${http}/-/reload";
        # The write-ahead log of metrics takes up to 60 s to give up on a
        # sink that is down.
        TimeoutStopSec = "90s";
        # The machine's node metrics read the
        # mount table of PID 1 (Alloy's own lists every filesystem as
        # read-only) and measure each mount point from here, /home through
        # the read-only view that DynamicUser implies.
        ProtectHome = "read-only";
        ProtectProc = "default";
        ProtectControlGroups = true;
      };
    };
  };
}
