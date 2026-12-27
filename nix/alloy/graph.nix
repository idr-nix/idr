# The components that the collector runs: per sink those that deliver to it,
# and per source those that collect what it declares and a route takes. Each
# is {type, label, origin, body}; the label names the component's state
# directory, so the scheme stays as it is.
{
  lib,
  top,
}: {
  cfg,
  routes,
  inventory,
  # The collector's egress gateways, by name.
  gateways,
  # Whether the scrapes pass the types of their metrics on.
  typed,
  containerJournals,
  # The collector's file of Beyla's prefix, as Beyla's environment.
  beylaEnvironment,
}: let
  inherit (top.idr-lib.alloy) expr block;
  identifier = top.idr-lib.alloy.componentIdentifier;
  inherit (routes) sources sinksOf;
  seconds = top.idr-lib.seconds;
  # Go's durations have no days.
  duration = count: "${toString count}s";
  machine = inventory.machine.name;

  sinkLabel = name: "k_${identifier name}";
  sourceLabel = name: "s_${identifier name}";
  declarationLabel = source: name: "${sourceLabel source}__${identifier name}";
  containerLabel = container: sink: "c_${identifier container}__${sinkLabel sink}";
  stagesLabel = name: "j_${identifier name}";
  component = type: label: origin: body: {inherit type label origin body;};

  # Relabelling: a replacement expands $, and a regex is anchored.
  replacement = lib.replaceStrings ["$"] ["$$"];
  alternation = names: lib.concatMapStringsSep "|" lib.escapeRegex names;
  # Every instance of a template such as sshd@.service.
  instances = template: let
    parts = builtins.match "(.+)@\\.([a-z]+)" template;
  in "${lib.escapeRegex (lib.head parts)}@.+\\.${lib.last parts}";
  stamp = label: value:
    block {
      target_label = label;
      replacement = replacement value;
    };
  # A sender's conflicting label is kept with the prefix exported_, as a
  # scrape keeps it.
  exported = label:
    block {
      source_labels = [label];
      regex = "(.+)";
      target_label = "exported_${label}";
    };

  # The labels that the collector puts on a source's metrics and profiles.
  identity = name:
    sources.${name}.labels
    // {
      inherit machine;
      source = name;
      job = name;
      instance = machine;
    };
  # The receiver of an otlp sink makes a metric of unknown type a gauge.
  # Every scrape passes the types on, or none: a running scrape keeps the
  # honor_metadata that it started with, so a route that took one to an
  # otlp sink would have to wait for a restart.
  scrapeDefaults =
    {
      follow_redirects = false;
      body_size_limit = "64MiB";
    }
    // lib.optionalAttrs typed {honor_metadata = true;};
  receivers = kind: export: sinks: map (sink: expr "${kind}.${sinkLabel sink}.${export}") sinks;
  # An otlp sink takes Prometheus metrics as OTLP.
  metricsReceivers = map (name:
    if cfg.sinks.${name}.kind == "otlp"
    then expr "otelcol.receiver.prometheus.${sinkLabel name}.receiver"
    else remoteWriteReceiver name);
  remoteWriteReceiver = name: expr "prometheus.remote_write.${cfg.sinks.${name}.destinationLabel}.receiver";

  url = sink:
    if sink.url != null
    then sink.url
    else "http://${toString sink.id}.mesh:${toString sink.port}";
  tenant = sink: lib.optionalAttrs (sink.tenant != null) {"X-Scope-OrgID" = sink.tenant;};
  queue = sink:
    block {
      storage = expr "otelcol.storage.file.${sink.destinationLabel}.handler";
      sizer = "bytes";
      queue_size = top.idr-lib.bytes sink.queueSize;
    };
  # The forward proxy of the sink's egress gateway.
  proxy = sink:
    lib.optionalAttrs (sink.egressGateway != null) {
      proxy_url = gateways.${sink.egressGateway}.egress.forwardProxy.url or null;
    };
  # The proxy and the credentials of an endpoint of loki.write,
  # prometheus.remote_write or pyroscope.write, which read a secret's file
  # for each request.
  access = sink: let
    inherit (sink.auth) basic bearer;
  in
    proxy sink
    // lib.optionalAttrs (basic != null) {
      basic_auth = block {
        inherit (basic) username;
        password_file = toString basic.password.path;
      };
    }
    // lib.optionalAttrs (bearer != null) {bearer_token_file = toString bearer.path;};
  # The client of an otelcol exporter: the proxy, and the credentials that
  # the sink's auth component adds.
  client = name: sink: endpoint:
    {
      inherit endpoint;
      headers = tenant sink;
    }
    // proxy sink
    // lib.optionalAttrs (sink.auth.basic != null) {auth = expr "otelcol.auth.basic.${sinkLabel name}.handler";}
    // lib.optionalAttrs (sink.auth.bearer != null) {auth = expr "otelcol.auth.bearer.${sinkLabel name}.handler";};
  credentials = name: sink: let
    origin = "sink ${name}";
  in
    lib.optional (sink.auth.basic != null) (component "otelcol.auth.basic" (sinkLabel name) origin {
      # Watched, and read again when it changes.
      client_auth = block {
        inherit (sink.auth.basic) username;
        password_file = toString sink.auth.basic.password.path;
      };
      # Alloy also builds the component's half for receivers, which fails
      # without a source of users; this one has none.
      htpasswd = block {file = "/dev/null";};
    })
    # It takes the token only as a value, which local.file reads again when
    # the file changes.
    ++ lib.optional (sink.auth.bearer != null) (component "otelcol.auth.bearer" (sinkLabel name) origin {
      token = sink.auth.bearer;
    });
  # Everything that an OTLP/HTTP exporter holds while the sink is down is
  # in its queue on disk.
  otlpHttp = name: sink: endpoint: {
    client = block (client name sink endpoint);
    retry_on_failure = block {max_elapsed_time = "0s";};
    sending_queue = queue sink;
  };
  pyroscopeEndpoint = name: let
    sink = cfg.sinks.${name};
  in
    {
      url = url sink;
      headers = tenant sink;
      remote_timeout = "3s";
      max_backoff_retries = 2;
      follow_redirects = false;
    }
    // access sink;
  # A write per set of sinks that a source's profiles go to, the sink's own
  # for one: one write with several endpoints sends to them at once, while a
  # list of writes sends to one after the other, so a sink that is down
  # would hold up the others.
  pyroscopeWrite = sinks: lib.concatMapStringsSep "__" sinkLabel sinks;
  toPyroscope = sinks: [(expr "pyroscope.write.${pyroscopeWrite sinks}.receiver")];
  # A listener of Pyroscope's ingest and push APIs at host:port.
  receiveHttp = address: forward: let
    parts = builtins.match "(.+):([0-9]+)" address;
    host = lib.head parts;
  in {
    http = block {
      listen_address = host;
      listen_port = lib.toInt (lib.last parts);
    };
    # The component also runs a gRPC server that nothing uses, which would
    # listen on every address of the collector's namespace.
    grpc = block {listen_address = host;};
    forward_to = forward;
  };
  # Sources whose profiles the collector takes: those that they declare, and
  # those of their processes that the eBPF profiler takes.
  profiling = name: sources.${name}.profiles != {} || sources.${name}.pyroscope != null || (cfg.ebpf.active && lib.elem name routes.profiledProcesses);

  claiming = lib.filterAttrs (_: source: source.units != [] || source.templates != []) sources;
  # The source that claims the unit in a label, by its exact name or its
  # template: the journal's attribution, and that of eBPF profiles.
  claims = label: let
    # An exact unit wins over a template, so its rule comes later.
    templateRules = lib.concatLists (lib.mapAttrsToList (name: source:
      lib.optional (source.templates != []) (block {
        source_labels = [label];
        regex = lib.concatMapStringsSep "|" instances source.templates;
        target_label = "source";
        replacement = replacement name;
      }))
    claiming);
    unitRules = lib.concatLists (lib.mapAttrsToList (name: source:
      lib.optional (source.units != []) (block {
        source_labels = [label];
        regex = alternation source.units;
        target_label = "source";
        replacement = replacement name;
      }))
    claiming);
  in
    templateRules ++ unitRules;
  # Each source's own labels, on what the label source names it.
  labelsOf = names:
    lib.concatMap (name:
      lib.mapAttrsToList (label: value:
        block {
          source_labels = ["source"];
          regex = lib.escapeRegex name;
          target_label = label;
          replacement = replacement value;
        })
      sources.${name}.labels)
    names;

  # The unit of a journal entry.
  unitRules = [
    (block {
      source_labels = ["__journal__systemd_unit"];
      target_label = "__unit";
    })
    # PID 1's messages about a unit name it in UNIT=, which any sender can
    # set: only the trusted cgroup field tells that PID 1 wrote them.
    (block {
      source_labels = ["__journal__systemd_cgroup" "__journal_unit"];
      regex = "/init\\.scope;(.+)";
      target_label = "__unit";
    })
  ];
  detailRules = [
    (block {
      source_labels = ["__journal_priority_keyword"];
      target_label = "level";
    })
    (block {
      source_labels = ["__journal__pid"];
      target_label = "pid";
    })
    (block {
      source_labels = ["__journal_syslog_identifier"];
      target_label = "syslog_identifier";
    })
  ];

  # Journal entries to sources (the reader's own relabelling), then the
  # sources that the sink takes.
  journalRules = kept: let
    templates = lib.unique (lib.concatMap (source: source.templates) (lib.attrValues claiming));
    instanceOf = unit: template: let
      parts = builtins.match "(.+)@\\.([a-z]+)" template;
    in
      lib.hasPrefix "${lib.head parts}@" unit && lib.hasSuffix ".${lib.last parts}" unit && unit != template;
    # Instances of those templates that a source claims by name keep their
    # name.
    named = lib.filter (unit: lib.any (instanceOf unit) templates) (lib.concatMap (source: source.units) (lib.attrValues claiming));
  in
    unitRules
    ++ [
      # journald learns the unit from the sender's cgroup, which a process
      # that has already exited no longer has.
      (stamp "source" "unattributed")
      (block {
        source_labels = ["__unit"];
        regex = ".+";
        target_label = "source";
        replacement = "host";
      })
      (block {
        source_labels = ["__journal__transport"];
        regex = "(kernel|audit)";
        target_label = "source";
      })
    ]
    ++ claims "__unit"
    ++ [
      (block {
        source_labels = ["source"];
        target_label = "service_name";
      })
      # Structured metadata, never labels of a stream: an instance of a
      # template, as an SSH connection, would open one.
      (block {
        source_labels = ["__unit"];
        target_label = "unit";
      })
    ]
    ++ map (template:
      block {
        source_labels = ["__unit"];
        regex = instances template;
        target_label = "unit";
        replacement = replacement template;
      })
    templates
    ++ lib.optional (named != []) (block {
      source_labels = ["__unit"];
      regex = "(${alternation named})";
      target_label = "unit";
    })
    ++ detailRules
    ++ labelsOf kept
    ++ [
      (block {
        source_labels = ["source"];
        regex = alternation kept;
        action = "keep";
      })
    ];

  # The readers of the journal of the sources whose logs go to the sink, when
  # there are any: the machine's, and one of each NixOS container whose unit
  # such a source claims.
  journalReader = name: sink: forward: let
    label = sinkLabel name;
    journal = routes.journalOf name;
    origin = "sink ${name}";
    max_age = duration (seconds sink.buffer);
    # The sources that declare stages for their entries, which then pass
    # these on the way to the sink. Every such source of the machine, also
    # one whose logs do not go to this sink: Alloy gives a reader its new
    # target before it stops reading by its old rules, so entries of a source
    # that has just left the sink can still arrive.
    staging = lib.filter (source: sources.${source}.journal.stages != []) (lib.attrNames sources);
    entry =
      if staging == []
      then forward
      else expr "loki.process.${stagesLabel name}.receiver";
    # A declaration as blocks, the stages inside a match too, in its order.
    stages = body:
      map (lib.mapAttrs (stage: inner:
        if lib.hasPrefix "stage." stage
        then block (stages inner)
        else inner)) (lib.filter lib.isAttrs (lib.toList body));
  in
    lib.optionals (journal != []) [
      # The local reader also takes initrd entries, which can have a
      # different machine ID from the running host.
      (component "loki.source.journal" label origin {
        forward_to = [entry];
        inherit max_age;
        labels = {
          inherit machine;
          # Keeps a source's journal stream apart from its stream of logs
          # pushed with OTLP, which has the same machine, source and
          # service_name. Loki refuses an entry more than an hour older than
          # the newest of its stream, for good, so two writers to one stream
          # would lose their backlog after an outage. Never drop or rename it.
          job = "journal";
        };
        relabel_rules = expr "loki.relabel.${label}.rules";
      })
      # Holds the reader's rules only.
      (component "loki.relabel" label origin {
        forward_to = [];
        rule = journalRules journal;
      })
    ]
    # A component of its own: what a source's stages extract stays out of
    # the sink's stages, and a match holds each source to its own entries.
    ++ lib.optional (journal != [] && staging != []) (component "loki.process" (stagesLabel name) origin {
      forward_to = [forward];
      "stage.match" = map (source: block ([{selector = "{source=${builtins.toJSON source}}";}] ++ stages sources.${source}.journal.stages)) staging;
    })
    ++ lib.concatMap (source:
      map (container:
        component "loki.source.journal" (containerLabel container name) "container ${container} of sink ${name}" {
          forward_to = [entry];
          path = toString containerJournals.${container};
          inherit max_age;
          labels =
            sources.${source}.labels
            // {
              inherit machine source;
              service_name = source;
              # One writer per stream, as the machine's reader explains: that
              # reader takes the journal of the container's unit on the
              # machine, and a source may claim several containers.
              job = "container@${container}";
            };
          relabel_rules = expr "loki.relabel.containers.rules";
        })
      (routes.containersOf source))
    journal;
  # The rules of the readers of containers, whose entries are their source's.
  containerRules = lib.optional (routes.containers != []) (component "loki.relabel" "containers" "the readers of NixOS containers" {
    forward_to = [];
    rule =
      unitRules
      ++ [
        (block {
          source_labels = ["__unit"];
          target_label = "unit";
        })
      ]
      ++ detailRules;
  });

  loki = name: sink: let
    label = sinkLabel name;
    origin = "sink ${name}";
  in
    journalReader name sink (expr "loki.process.${label}.receiver")
    ++ [
      (component "loki.process" label origin {
        forward_to = [(expr "loki.write.${label}.receiver")];
        # Moves these labels into structured metadata.
        "stage.structured_metadata" = block {
          values = lib.genAttrs ["unit" "level" "pid" "syslog_identifier"] (_: "");
        };
      })
      (component "loki.write" label origin {
        endpoint = block ({
            url = "${url sink}/loki/api/v1/push";
            follow_redirects = false;
            # The reader waits while the backend is down, and its entries
            # stay in the journal.
            max_backoff_retries = 0;
            max_backoff_period = "1m";
          }
          // lib.optionalAttrs (sink.tenant != null) {tenant_id = sink.tenant;}
          // access sink);
      })
      (component "otelcol.processor.batch" label origin {
        output = block {logs = [(expr "otelcol.exporter.otlphttp.${label}.input")];};
      })
      # It cannot refuse redirects: a Loki that answered with one would have
      # the logs sent where it names.
      (component "otelcol.exporter.otlphttp" label origin (otlpHttp name sink "${url sink}/otlp"))
    ]
    ++ credentials name sink;

  mimir = name: sink: [
    (component "prometheus.remote_write" sink.destinationLabel "sink ${name}" {
      endpoint = block ({
          url =
            if sink.url != null
            then sink.url
            else "${url sink}/api/v1/push";
          headers = tenant sink;
          send_native_histograms = true;
          follow_redirects = false;
        }
        // access sink);
      wal = block {
        max_keepalive_time = duration (seconds sink.buffer + 300);
        truncate_frequency = duration (seconds sink.buffer / 2);
      };
    })
  ];

  # Over OTLP/HTTP outside the mesh, which takes the proxy of a gateway.
  tempo = name: sink: let
    label = sinkLabel name;
    exporter =
      if sink.url != null
      then "otlphttp"
      else "otlp";
  in
    [
      (component "otelcol.processor.batch" label "sink ${name}" {
        output = block {traces = [(expr "otelcol.exporter.${exporter}.${label}.input")];};
      })
      (component "otelcol.exporter.${exporter}" label "sink ${name}" (
        if sink.url != null
        then otlpHttp name sink sink.url
        else {
          client = block {
            endpoint = "${sink.id}.mesh:${toString sink.port}";
            # Inside WireGuard.
            tls = block {insecure = true;};
            headers = tenant sink;
          };
          retry_on_failure = block {max_elapsed_time = "0s";};
          sending_queue = queue sink;
        }
      ))
    ]
    ++ credentials name sink;

  pyroscope = name: _: [
    (component "pyroscope.write" (sinkLabel name) "sink ${name}" {
      endpoint = block (pyroscopeEndpoint name);
    })
  ];

  # Logs, metrics and traces through one exporter, whose queue keeps each
  # signal apart.
  otlp = name: sink: let
    label = sinkLabel name;
    origin = "sink ${name}";
    batch = [(expr "otelcol.processor.batch.${label}.input")];
    exporter = [(expr "otelcol.exporter.otlphttp.${label}.input")];
    journal = routes.journalOf name;
  in
    journalReader name sink (expr "otelcol.receiver.loki.${label}.receiver")
    ++ lib.optionals (journal != []) [
      # The entries' labels and structured metadata become attributes of
      # each record.
      (component "otelcol.receiver.loki" label origin {
        output = block {logs = [(expr "otelcol.processor.groupbyattrs.${label}.input")];};
      })
      # The source's identity becomes the resource, as of the logs that its
      # programs push.
      (component "otelcol.processor.groupbyattrs" label origin {
        keys = lib.unique (["machine" "source"] ++ lib.concatMap (source: lib.attrNames sources.${source}.labels) journal);
        output = block {logs = [(expr "otelcol.processor.transform.${label}.input")];};
      })
      (component "otelcol.processor.transform" label origin {
        log_statements = [
          (block {
            context = "resource";
            statements = ["set(attributes[\"service.name\"], attributes[\"source\"])"];
          })
          # The copy of the source for Loki's index, and the receiver's hint
          # for a conversion back to Loki.
          (block {
            context = "log";
            statements = ["delete_key(attributes, \"service_name\")" "delete_key(attributes, \"loki.attribute.labels\")"];
          })
        ];
        output = block {logs = batch;};
      })
    ]
    ++ [
      (component "otelcol.receiver.prometheus" label origin {
        output = block {metrics = batch;};
      })
      (component "otelcol.processor.batch" label origin {
        output = block (lib.genAttrs ["logs" "metrics" "traces"] (_: exporter));
      })
      # It cannot refuse redirects; through a gateway, they reach only the
      # hosts that its forward proxy lists.
      (component "otelcol.exporter.otlphttp" label origin (otlpHttp name sink (url sink)))
    ]
    ++ credentials name sink;

  perSink = lib.concatLists (lib.mapAttrsToList (name: sink:
    {
      inherit loki mimir tempo pyroscope otlp;
    }
    .${
      sink.kind
    }
    name
    sink)
  cfg.sinks);

  profileSets = lib.unique (lib.filter (sinks: lib.length sinks > 1) (map (name: sinksOf name "profiles") (lib.filter profiling (lib.attrNames sources))));
  writes = map (sinks:
    component "pyroscope.write" (pyroscopeWrite sinks) "sinks ${lib.concatStringsSep " and " sinks}" {
      endpoint = map (name: block (pyroscopeEndpoint name)) sinks;
    })
  profileSets;
  storage = lib.mapAttrsToList (name: sink:
    component "otelcol.storage.file" sink.destinationLabel "queue of sink ${name}" {
      fsync = true;
      compaction = block {
        on_start = true;
        on_rebound = true;
      };
    })
  (lib.filterAttrs (_: sink: lib.elem sink.kind ["loki" "tempo" "otlp"]) cfg.sinks);

  # An exporter of the collector's own whose targets carry a source's identity.
  exporter = {
    type,
    label,
    scrape,
    origin,
    name,
    endpoint,
    body,
  }: let
    sinks = sinksOf name "metrics";
  in
    lib.optionals (sinks != []) [
      (component type label origin body)
      (component "discovery.relabel" label origin {
        targets = expr "${type}.${label}.targets";
        rule = lib.mapAttrsToList stamp (identity name // {inherit endpoint;});
      })
      (component "prometheus.scrape" scrape origin (scrapeDefaults
        // {
          targets = expr "discovery.relabel.${label}.output";
          forward_to = metricsReceivers sinks;
        }))
    ];

  set = key: value: "set(attributes[${builtins.toJSON key}], ${builtins.toJSON value})";
  # A Prometheus translator can turn punctuation into underscores.
  labelPattern = key: lib.concatMapStringsSep "[^A-Za-z0-9]+" lib.escapeRegex (lib.filter lib.isString (builtins.split "_+" key));
  # OTTL's set and delete_key touch only the first copy of a key.
  deleteAttributes = patterns: let
    regex = "^(?:${lib.concatStringsSep "|" patterns})$";
  in "delete_matching_keys(attributes, ${builtins.toJSON regex})";
  resource = statements:
    block {
      context = "resource";
      inherit statements;
    };

  perSource = name: let
    source = sources.${name};
    label = sourceLabel name;
    pulled = lib.concatLists (lib.mapAttrsToList (declaration: endpoint: let
      sinks = sinksOf name "metrics";
    in
      lib.optional (sinks != []) (component "prometheus.scrape" (declarationLabel name declaration) "metrics ${declaration} of source ${name}" (scrapeDefaults
        // {
          targets = [
            (identity name
              // {
                endpoint = declaration;
                __address__ = endpoint.address;
                __metrics_path__ = endpoint.path;
              })
          ];
          scrape_interval = duration endpoint.interval;
          # Alloy refuses a timeout above the interval only when it builds
          # the component, which `alloy validate` does not.
          scrape_timeout = duration (lib.min endpoint.interval 10);
          forward_to = metricsReceivers sinks;
        })))
    source.metrics);
    files = lib.optionals (source.files != null) (exporter {
      type = "prometheus.exporter.unix";
      inherit label name;
      scrape = declarationLabel name "files";
      origin = "metrics files of source ${name}";
      endpoint = "files";
      body = {
        set_collectors = ["textfile"];
        textfile = block {directory = source.files;};
      };
    });
    profileSinks = sinksOf name "profiles";
    profiles = lib.concatLists (lib.mapAttrsToList (declaration: endpoint:
      lib.optional (profileSinks != []) (component "pyroscope.scrape" (declarationLabel name declaration) "profiles ${declaration} of source ${name}" ({
          targets = [(identity name // {service_name = name;} // {__address__ = endpoint.address;})];
          forward_to = toPyroscope profileSinks;
          follow_redirects = false;
        }
        # The eBPF profiler's CPU profiles of the source have the same type
        # and labels: the source's CPU time would count twice.
        // lib.optionalAttrs cfg.ebpf.active {
          profiling_config = block {"profile.process_cpu" = block {enabled = false;};};
        })))
    source.profiles);
    # A receiver of the source's own: what arrives there is the source's,
    # whatever labels the sender sets.
    pushedProfiles = lib.optionals (source.pyroscope != null && profileSinks != []) [
      (component "pyroscope.receive_http" label "profiles pushed by source ${name}" (receiveHttp source.pyroscope.address [(expr "pyroscope.relabel.${label}.receiver")]))
      (component "pyroscope.relabel" label "profiles pushed by source ${name}" {
        forward_to = toPyroscope profileSinks;
        rule = lib.mapAttrsToList stamp (identity name // {service_name = name;});
      })
    ];

    # Signals that the program pushes and a route takes: a signal that has
    # no sink stays out of the receiver, which then refuses it for good,
    # where an empty pipeline would ask the program to retry.
    pushed = lib.filter (signal: sinksOf name signal != []) (routes.pushed name);
    has = signal: lib.elem signal pushed;
    # Metrics go to an otlp sink in OTLP, with their types, and to a mimir
    # sink through Alloy's Prometheus pipeline, which the identity
    # stamped for an otlp sink would confuse: the receiver hands them to
    # each on its own.
    otlpMetrics = lib.filter (sink: cfg.sinks.${sink}.kind == "otlp") (sinksOf name "metrics");
    promMetrics = lib.subtractLists otlpMetrics (sinksOf name "metrics");
    transformed = lib.filter (signal: signal != "metrics" || otlpMetrics != []) pushed;
    stamps = lib.mapAttrsToList set (source.labels
      // {
        inherit machine;
        source = name;
      });
    identityPatterns = ["machine" "source"] ++ map labelPattern (lib.attrNames source.labels);
    exportedFrom = label: value: "set(attributes[\"exported_${label}\"], ${value}) where ${value} != nil";
    sent = key: "resource.attributes[${builtins.toJSON key}]";
    otlp = lib.optionals (pushed != []) ([
        (component "otelcol.receiver.otlp" label "OTLP of source ${name}" {
          grpc = block {endpoint = source.otlp.grpc;};
          http = block {endpoint = source.otlp.http;};
          output = block (lib.genAttrs pushed (signal:
            lib.optional (lib.elem signal transformed) (expr "otelcol.processor.transform.${label}.input")
            ++ lib.optional (signal == "metrics" && promMetrics != []) (expr "otelcol.exporter.prometheus.${label}.input")));
        })
      ]
      ++ lib.optional (transformed != []) (component "otelcol.processor.transform" label "OTLP of source ${name}" ({
          output = block ({}
            // lib.optionalAttrs (has "traces") {traces = receivers "otelcol.processor.batch" "input" (sinksOf name "traces");}
            // lib.optionalAttrs (has "logs") {logs = receivers "otelcol.processor.batch" "input" (sinksOf name "logs");}
            // lib.optionalAttrs (otlpMetrics != []) {metrics = receivers "otelcol.processor.batch" "input" otlpMetrics;});
        }
        // lib.optionalAttrs (has "traces") {
          # Keep the first name the program sent, with the source as the
          # default for a missing name or the SDK fallback.
          trace_statements = resource ([
              "set(cache[\"service.name\"], attributes[\"service.name\"])"
              (deleteAttributes (identityPatterns ++ ["service\\.name"]))
              "set(attributes[\"service.name\"], cache[\"service.name\"])"
              "${set "service.name" name} where attributes[\"service.name\"] == nil or IsMatch(attributes[\"service.name\"], \"^unknown_service(:|$)\")"
            ]
            ++ stamps);
        }
        // lib.optionalAttrs (has "logs") {
          # Loki indexes service.name and the labels that the collectors
          # of every machine set, not only this source's, and no label
          # name has a dot. The program's own service.name and attributes
          # without a dot stay as <name>.sender, which Loki keeps as
          # structured metadata: the program opens no stream.
          log_statements = resource (["replace_all_patterns(attributes, \"key\", \"^[^.]+$\", \"$0.sender\")"]
            ++ stamps
            ++ [
              "set(attributes[\"service.name.sender\"], attributes[\"service.name\"]) where attributes[\"service.name\"] != nil"
              (set "service.name" name)
            ]);
        }
        // lib.optionalAttrs (otlpMetrics != []) {
          # The labels of a mimir sink: the identity on each data point,
          # whose attributes Prometheus-compatible backends make labels,
          # and on the resource, whose service.name and service.instance.id
          # they make job and instance. The program's own job and instance
          # become exported_job and exported_instance, a data point's
          # before the resource's, as Alloy's Prometheus pipeline takes
          # them. The data points come first, as they read the resource
          # that the program sent.
          metric_statements = [
            (block {
              context = "datapoint";
              statements =
                [
                  (exportedFrom "job" (sent "service.name"))
                  "set(attributes[\"exported_job\"], Concat([${sent "service.namespace"}, ${sent "service.name"}], \"/\")) where ${sent "service.name"} != nil and ${sent "service.namespace"} != nil"
                  (exportedFrom "instance" (sent "service.instance.id"))
                  (exportedFrom "job" "attributes[\"job\"]")
                  (exportedFrom "instance" "attributes[\"instance\"]")
                  (deleteAttributes (["job" "instance"] ++ identityPatterns))
                ]
                ++ stamps;
            })
            (resource ([(deleteAttributes (identityPatterns ++ ["service\\.name" "service\\.instance\\.id" "service\\.namespace"]))]
              ++ stamps
              ++ [
                (set "service.name" name)
                (set "service.instance.id" machine)
              ]))
          ];
        }))
      ++ lib.optionals (promMetrics != []) [
        (component "otelcol.exporter.prometheus" label "OTLP of source ${name}" {
          forward_to = [(expr "prometheus.relabel.${label}.receiver")];
        })
        (component "prometheus.relabel" label "OTLP of source ${name}" {
          forward_to = map remoteWriteReceiver promMetrics;
          rule = [(exported "job") (exported "instance")] ++ lib.mapAttrsToList stamp (identity name);
        })
      ]);
  in
    pulled ++ files ++ profiles ++ pushedProfiles ++ otlp;

  # Node metrics of the machine, by the collectors that do not depend on
  # the network namespace that the collector runs in.
  host = exporter {
    type = "prometheus.exporter.unix";
    label = "host";
    scrape = "host";
    origin = "the machine's node metrics";
    name = "host";
    endpoint = "node";
    body.set_collectors = ["cpu" "meminfo" "loadavg" "pressure" "diskstats" "filesystem" "filefd" "vmstat" "stat" "time" "uname" "os" "zfs" "hwmon" "nvme" "thermal_zone" "edac" "entropy" "mdadm"];
  };
  self = exporter {
    type = "prometheus.exporter.self";
    label = "alloy";
    scrape = "alloy";
    origin = "the collector's own metrics";
    name = inventory.collector;
    endpoint = "alloy";
    body = {};
  };

  # Where the collector's own metrics go.
  metricsSinks = sinksOf inventory.collector "metrics";

  # The profiles that the eBPF profiler pushes, of every process with the
  # unit that it runs in. The receiver hands them at once to a relabelling
  # per set of sinks, which tells each one's source by its unit as the
  # journal's reader does and keeps the sources that go to its sinks: a
  # relabelling hands what it keeps to one component after the other, so
  # a sink that is down would hold up the others.
  ebpf = let
    origin = "the eBPF profiler";
    sets = lib.unique (map (name: sinksOf name "profiles") routes.profiledProcesses);
    relabelOf = sinks: "ebpf__${pyroscopeWrite sinks}";
    relabel = sinks: let
      kept = lib.filter (name: sinksOf name "profiles" == sinks) routes.profiledProcesses;
    in
      component "pyroscope.relabel" (relabelOf sinks) origin {
        forward_to = toPyroscope sinks;
        rule =
          [
            # Processes outside every unit, as the kernel's threads, are
            # the kernel's.
            (stamp "source" "kernel")
            (block {
              source_labels = ["unit"];
              regex = ".+";
              target_label = "source";
              replacement = "host";
            })
          ]
          ++ claims "unit"
          ++ [
            (block {
              source_labels = ["source"];
              regex = alternation kept;
              action = "keep";
            })
            (block {
              source_labels = ["source"];
              target_label = "service_name";
            })
            (block {
              source_labels = ["source"];
              target_label = "job";
            })
            (stamp "machine" machine)
            (stamp "instance" machine)
          ]
          ++ labelsOf kept
          ++ [
            # Instances of templates and sessions would each make profiles
            # of their own. The receiver names the profile type app_name.
            (block {
              regex = "unit|app_name";
              action = "labeldrop";
            })
          ];
      };
  in
    lib.optionals cfg.ebpf.active (
      [
        (component "pyroscope.receive_http" "ebpf" origin (receiveHttp "127.0.0.1:${toString cfg.ebpf.receiverPort}" (map (sinks: expr "pyroscope.relabel.${relabelOf sinks}.receiver") sets)))
      ]
      ++ map relabel sets
      # Its own metrics, which tell whether it profiles.
      ++ lib.optional (metricsSinks != []) (component "prometheus.scrape" "ebpf" origin (scrapeDefaults
        // {
          targets = [(identity inventory.collector // {endpoint = "ebpf";} // {__address__ = "127.0.0.1:${toString cfg.ebpf.port}";})];
          forward_to = metricsReceivers metricsSinks;
        }))
    );

  # The spans and metrics that Beyla records of the processes that the
  # sources select. The collector gives each the unit of its process, by
  # the PID in its instance ID behind Beyla's prefix, tells the source by
  # the unit, as of eBPF profiles, and keeps per set of sinks the sources
  # that enable Beyla and whose signal goes to these sinks.
  beyla = let
    origin = "Beyla";
    setsOf = signal: lib.unique (map (name: sinksOf name signal) (routes.instrumented signal));
    keptBy = signal: sinks: lib.filter (name: sinksOf name signal == sinks) (routes.instrumented signal);
    setLabel = sinks: "beyla__${lib.concatMapStringsSep "__" sinkLabel sinks}";
    traced = routes.instrumented "traces";
    measured = routes.instrumented "metrics";
    prefix = "string.trim_prefix(local.file.beyla.content, \"BEYLA_HOSTNAME=\")";
    # A string with the prefix between two parts.
    withPrefix = before: after: expr "${builtins.toJSON before} + ${prefix} + ${builtins.toJSON after}";
    # As claims below, in OTTL.
    unitIs = regex: "IsMatch(cache[\"unit\"], ${builtins.toJSON "^(?:${regex})$"})";
    claimed =
      lib.concatLists (lib.mapAttrsToList (name: source: lib.optional (source.templates != []) "${set "source" name} where ${unitIs (lib.concatMapStringsSep "|" instances source.templates)}") claiming)
      ++ lib.concatLists (lib.mapAttrsToList (name: source: lib.optional (source.units != []) "${set "source" name} where ${unitIs (alternation source.units)}") claiming);
    labelled = lib.concatMap (name: lib.mapAttrsToList (label: value: "${set label value} where attributes[\"source\"] == ${builtins.toJSON name}") sources.${name}.labels) traced;
    processes = lib.concatLists (lib.mapAttrsToList (type: lib.mapAttrsToList (label: component type label origin)) (import ./processes.nix {inherit block expr;}));
    common =
      processes
      ++ [
        (component "local.file" "beyla" origin {filename = beylaEnvironment;})
        # The units of processes by their PID as the address.
        (component "discovery.relabel" "beyla" origin {
          targets = expr "discovery.relabel.units.output";
          rule = [
            (block {
              source_labels = ["unit"];
              regex = ".+";
              action = "keep";
            })
            (block {
              source_labels = ["__process_pid__"];
              target_label = "__address__";
            })
            (block {
              regex = "unit|__address__";
              action = "labelkeep";
            })
          ];
        })
      ];
    tracing = lib.optionals (traced != []) ([
        (component "otelcol.receiver.otlp" "beyla" origin {
          grpc = block {endpoint = "127.0.0.1:${toString cfg.beyla.tracesPort}";};
          output = block {traces = [(expr "otelcol.processor.transform.beyla_pid.input")];};
        })
        # The PID as the attribute ip, which the processor below matches to
        # the address of a process.
        (component "otelcol.processor.transform" "beyla_pid" origin {
          error_mode = "ignore";
          # The paths name their context: Alloy logs a statement whose paths
          # it completes, and this one holds the prefix.
          trace_statements = resource [
            # Whatever the process set; OTTL's delete_key would leave a
            # second copy of a key.
            "delete_matching_keys(resource.attributes, \"^(?:ip|unit)$\")"
            (withPrefix "merge_maps(resource.cache, ExtractPatterns(resource.attributes[\"service.instance.id\"], \"^" ":(?P<pid>[0-9]+)$\"), \"upsert\")")
            "set(resource.attributes[\"ip\"], resource.cache[\"pid\"])"
          ];
          output = block {traces = [(expr "otelcol.processor.discovery.beyla.input")];};
        })
        (component "otelcol.processor.discovery" "beyla" origin {
          targets = expr "discovery.relabel.beyla.output";
          pod_associations = ["ip"];
          output = block {traces = [(expr "otelcol.processor.transform.beyla.input")];};
        })
        # Keep the name that Beyla gave the process; the prefix stays here.
        (component "otelcol.processor.transform" "beyla" origin {
          error_mode = "ignore";
          trace_statements = resource ([
              "set(cache[\"unit\"], attributes[\"unit\"])"
              "set(cache[\"service.name\"], attributes[\"service.name\"])"
              (deleteAttributes (["ip" "machine" "source" "unit" "service\\.name"] ++ map labelPattern (lib.unique (lib.concatMap (name: lib.attrNames sources.${name}.labels) traced))))
              "set(attributes[\"service.name\"], cache[\"service.name\"])"
              "set(attributes[\"host.name\"], ${builtins.toJSON machine})"
              "replace_pattern(attributes[\"service.instance.id\"], \"^[^:]*:\", ${builtins.toJSON "${machine}:"})"
            ]
            ++ claimed
            ++ [(set "machine" machine)]
            ++ labelled);
          output = block {traces = map (sinks: expr "otelcol.processor.filter.${setLabel sinks}.input") (setsOf "traces");};
        })
      ]
      ++ map (sinks:
        component "otelcol.processor.filter" (setLabel sinks) origin {
          error_mode = "ignore";
          traces = block {span = ["resource.attributes[\"source\"] == nil or not IsMatch(resource.attributes[\"source\"], ${builtins.toJSON "^(?:${alternation (keptBy "traces" sinks)})$"})"];};
          output = block {traces = receivers "otelcol.processor.batch" "input" sinks;};
        })
      (setsOf "traces"));
    measuring = lib.optionals (measured != []) ([
        # The instance ID of each process, as Beyla's series have it.
        (component "discovery.relabel" "beyla_instances" origin {
          targets = expr "discovery.relabel.beyla.output";
          rule = block {
            source_labels = ["__address__"];
            target_label = "instance";
            replacement = withPrefix "" ":$1";
          };
        })
        (component "prometheus.scrape" "beyla_processes" origin (scrapeDefaults
          // {
            targets = [{__address__ = "127.0.0.1:${toString cfg.beyla.metricsPort}";}];
            # Beyla's instance names the process.
            honor_labels = true;
            forward_to = [(expr "prometheus.relabel.beyla.receiver")];
          }))
        (component "prometheus.relabel" "beyla" origin {
          forward_to = [(expr "prometheus.enrich.beyla.receiver")];
          rule = block {
            regex = "unit";
            action = "labeldrop";
          };
        })
        (component "prometheus.enrich" "beyla" origin {
          targets = expr "discovery.relabel.beyla_instances.output";
          target_to_metric_match.instance = "instance";
          labels_to_copy = ["unit"];
          forward_to = map (sinks: expr "prometheus.relabel.${setLabel sinks}.receiver") (setsOf "metrics");
        })
      ]
      ++ map (sinks: let
        kept = keptBy "metrics" sinks;
      in
        component "prometheus.relabel" (setLabel sinks) origin {
          forward_to = metricsReceivers sinks;
          rule =
            [
              # The prefix stays here.
              (block {
                source_labels = ["instance"];
                regex = "[^:]*:([0-9]+)";
                target_label = "instance";
                replacement = "${replacement machine}:$1";
              })
              (block {
                source_labels = ["host_name"];
                regex = ".+";
                target_label = "host_name";
                replacement = replacement machine;
              })
              (exported "job")
              (exported "instance")
              (stamp "source" "")
            ]
            ++ claims "unit"
            ++ [
              (block {
                source_labels = ["source"];
                regex = alternation kept;
                action = "keep";
              })
              (block {
                source_labels = ["source"];
                target_label = "job";
              })
              (stamp "machine" machine)
              (stamp "instance" machine)
              (stamp "endpoint" "beyla")
            ]
            ++ labelsOf kept
            ++ [
              (block {
                regex = "unit";
                action = "labeldrop";
              })
            ];
        })
      (setsOf "metrics"));
  in
    lib.optionals cfg.beyla.active (
      common
      ++ tracing
      ++ measuring
      ++ exporter {
        type = "prometheus.exporter.unix";
        label = "beyla_systemd";
        scrape = "beyla_systemd";
        origin = "Beyla's systemd unit";
        name = inventory.collector;
        endpoint = "beyla-systemd";
        body = {
          set_collectors = ["systemd"];
          systemd = block {
            unit_include = "^${lib.escapeRegex "${inventory.collector}-beyla.service"}$";
            enable_restarts = true;
          };
        };
      }
      # Beyla's own metrics, which tell whether it runs.
      ++ lib.optional (metricsSinks != []) (component "prometheus.scrape" "beyla" origin (scrapeDefaults
        // {
          targets = [(identity inventory.collector // {endpoint = "beyla";} // {__address__ = "127.0.0.1:${toString cfg.beyla.metricsPort}";})];
          metrics_path = "/internal/metrics";
          forward_to = metricsReceivers metricsSinks;
        }))
    );
in
  perSink
  ++ writes
  ++ storage
  ++ containerRules
  ++ lib.optionals (inventory != null) (host ++ self ++ ebpf ++ beyla ++ lib.concatMap perSource (lib.attrNames sources))
