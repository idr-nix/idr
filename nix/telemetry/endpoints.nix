# What a source declares, as a modular service's idr.telemetry and as a host
# source of the machine, and the checks of the declarations.
{
  lib,
  top,
}: let
  inherit (lib) mkOption types;
  inherit (top.idr-lib.types.jsonMergedBy {key = _: null;}) json;
  port = types.ints.between 1 65535;
  reserved = ["machine" "source" "job" "instance" "endpoint" "service_name" "unit" "level" "pid" "syslog_identifier"];
  # The stages of `loki.process` that change an entry's line or time, or drop
  # the entry. The others write labels, structured metadata, the tenant or
  # metrics of the collector: with them a source could take another one's
  # identity or open a stream for each value of a label.
  journalStages = map (kind: "stage.${kind}") ["decolorize" "drop" "json" "logfmt" "luhn" "match" "multiline" "output" "regex" "replace" "template" "timestamp"];
  # The parts of a stage's body, which is a list where the order of its
  # stages matters.
  parts = body: lib.filter lib.isAttrs (lib.toList body);
  isStage = lib.hasPrefix "stage.";
  # Every stage of a declaration with its body, those inside its matches too.
  stagesOf = body: lib.concatMap (part: lib.concatLists (lib.mapAttrsToList (name: inner: lib.optionals (isStage name) ([{inherit name inner;}] ++ stagesOf inner)) part)) (parts body);
  # A declaration's name names its copy of a metrics file, the follower of a
  # log file and its entries, and the collector's components.
  validName = name: builtins.match "[A-Za-z0-9][A-Za-z0-9_-]*" name != null;
  # A path component other than . and ..
  component = "([^/.][^/]*|\\.[^/.][^/]*|\\.\\.[^/]+)";

  tcp = unit: extra:
    types.submodule {
      options =
        {
          port = mkOption {
            type = port;
            description = "TCP port that the program listens on.";
          };
          tls = mkOption {
            default = null;
            type = types.nullOr (types.submodule {
              options = {
                serverName = mkOption {
                  type = types.addCheck (types.strMatching "([*][.])?[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?") (name: !(top.idr-lib.isIPv4 (lib.removePrefix "*." name)));
                  description = "DNS name for SNI and certificate verification. For a local listener with a generated name, *.example.org accepts one label under example.org and omits SNI. The connection always goes to tcp.address.";
                };
                client = mkOption {
                  default = null;
                  type = types.nullOr (types.submodule {
                    options = {
                      cert = mkOption {
                        type = top.idr-lib.types.secret;
                        description = "PEM certificate chain for the scrape gateway as an HTTPS client.";
                      };
                      certKey = mkOption {
                        type = top.idr-lib.types.secret;
                        description = "Private key for this scrape's client certificate.";
                      };
                    };
                  });
                  description = "Present a client certificate to this listener. Null uses server authentication alone.";
                };
                caFile = mkOption {
                  type = types.nullOr types.pathInStore;
                  default = null;
                  description = "Public PEM bundle of trusted certificate authorities. Defaults to the machine's trust store.";
                };
              };
            });
            description = "Use HTTPS for this scrape, with the given server name and trust roots. Null selects HTTP.";
          };
          address = mkOption {
            type = top.idr-lib.types.ipAddress;
            default = "127.0.0.1";
            example = "::1";
            description = "Address that the program listens on, in the network namespace of `unit`. A proxy in that namespace connects to it.";
          };
          unit = mkOption ({default = null;} // unit);
        }
        // extra;
    };
  format = formats: default:
    mkOption {
      type = types.enum formats;
      inherit default;
      description = "How the signal reaches the collector: `otlp` is pushed by the program to `otlp.grpc` or `otlp.http`, and `pyroscope` with a Pyroscope SDK to `pyroscope.address`; `prometheus` and `pprof` are pulled from `tcp`, `prometheus` also read from `file`, and `text` logs are lines read from `file`.";
    };
  declarations = description: options:
    mkOption {
      type = types.attrsOf (types.submodule {inherit options;});
      default = {};
      inherit description;
    };
  timeSpan = description:
    mkOption {
      type = types.nullOr top.idr-lib.types.timeSpan;
      default = null;
      example = "5m";
      inherit description;
    };
  rule = types.submodule {
    options = {
      enable = mkOption {
        type = types.bool;
        default = true;
        description = "Whether the group has the rule.";
      };
      expr = mkOption {
        type = types.str;
        example = ''up{source="shop"} == 0'';
        description = "Expression in the group's language. The alert fires for each series that it returns.";
      };
      for = timeSpan "How long the expression must return a series before its alert fires; at once when null.";
      keep_firing_for = timeSpan "How long the alert keeps firing once the expression no longer returns its series.";
      labels = mkOption {
        type = types.attrsOf types.str;
        default = {};
        example = {severity = "page";};
        description = "Labels of the alert, beside those of its series, by names of letters, digits and `_`, beginning with a letter or `_`.";
      };
      annotations = mkOption {
        type = types.attrsOf types.str;
        default = {};
        example = {summary = "The shop on {{ $labels.machine }} answers no requests.";};
        description = "Annotations of the alert, which may use the ruler's templates, by names of letters, digits and `_`, beginning with a letter or `_`.";
      };
    };
  };
  group = types.submodule {
    options = {
      enable = mkOption {
        type = types.bool;
        default = true;
        description = "Whether the rulers evaluate the group.";
      };
      language = mkOption {
        type = types.enum ["promql" "logql"];
        default = "promql";
        description = "Language of the expressions: `promql` queries metrics, `logql` logs.";
      };
      interval = timeSpan "Time between two evaluations of the group; the ruler's own when null.";
      rules = mkOption {
        type = types.attrsOf rule;
        default = {};
        description = "Alerting rules by the names of their alerts: letters, digits and `_`, beginning with a letter or `_`.";
      };
      tests = mkOption {
        type = types.listOf (types.attrsOf types.anything);
        default = [];
        example = lib.literalExpression ''
          [
            {
              interval = "1m";
              input_series = [
                {
                  series = '''up{source="shop", machine="m1"}''';
                  values = "0x10";
                }
              ];
              alert_rule_test = [
                {
                  eval_time = "10m";
                  alertname = "ShopDown";
                  exp_alerts = [{exp_labels = {source = "shop"; machine = "m1"; severity = "page";};}];
                }
              ];
            }
          ]
        '';
        description = "Unit tests of a `promql` group, run while the machine is built: entries of the `tests` of a test file of `promtool test rules`. They test the group as the machine has it, with the rules' overrides.";
      };
    };
  };
  input = types.submodule {
    options = {
      signal = mkOption {
        type = types.enum ["logs" "metrics" "traces" "profiles"];
        description = "The signal that the dashboard queries through this input.";
      };
      source = mkOption {
        type = types.nullOr types.str;
        default = null;
        example = "loki-gateway";
        description = "Another source of the machine whose signal the input queries, such as a sub-service of the service; this source when null.";
      };
      optional = mkOption {
        type = types.bool;
        default = false;
        description = "Whether the dashboard goes to a Grafana that reads none of the tenants that receive the signal. Its variable then has no data source, and the panels that use it show no data.";
      };
      label = mkOption {
        type = types.nullOr types.str;
        default = null;
        example = "Logs";
        description = "Label of the input's variable, which a Grafana that reads several tenants of the signal shows as a selector.";
      };
    };
  };
  dashboard = types.submodule {
    options = {
      enable = mkOption {
        type = types.bool;
        default = true;
        description = "Whether the dashboard goes to Grafana.";
      };
      file = mkOption {
        type = types.path;
        example = lib.literalExpression "./dashboards/overview.json";
        description = ''
          The dashboard: Grafana's classic JSON model, or a resource of
          `dashboard.grafana.app/v2beta1` or `v2` with `apiVersion`, `kind`
          and `spec`. It refers to the data sources of each input by its
          variable, as `''${name}`. Its uid comes from the names of the
          source and the dashboard: a `uid` or `metadata.name` in the file
          is replaced. Grafana's own validation runs when Grafana's machine
          is built.
        '';
      };
      folder = mkOption {
        type = types.nullOr types.str;
        default = null;
        example = "Mesh";
        description = "Title of the folder that the dashboard goes to, below the folder that the Grafana role chooses for the dashboards of sources; that folder itself when null.";
      };
      inputs = mkOption {
        type = types.attrsOf input;
        default = {};
        example = lib.literalExpression ''{metrics.signal = "metrics"; logs = {signal = "logs"; optional = true;};}'';
        description = ''
          The data sources that the dashboard queries, by the names of
          their variables: letters, digits and `_`, beginning with a letter
          or `_`. A Grafana gives each input the data sources that read the
          tenants receiving the signal of the input's source, as a data
          source variable of the input's name: hidden with one data source,
          a selector with several.
        '';
      };
      sourceVariable = mkOption {
        type = types.nullOr types.str;
        default = null;
        example = "source";
        description = "Name of a hidden constant variable that holds the source's name, for a module that runs under several names to scope its queries, as `{source=\"$source\"}`.";
      };
    };
  };
in {
  inherit reserved;

  # `unit` is the declaration of `tcp.unit`, which differs between the two.
  options = {unit}: {
    labels = mkOption {
      type = types.attrsOf types.str;
      default = {};
      example = {team = "shop";};
      description = "Labels that the collector puts on every signal of this source, over the machine's `idr.telemetry.labels` of the same name. Names match `[a-z][a-z0-9_]*` and are none of ${lib.concatMapStringsSep ", " (name: "`${name}`") reserved}.";
    };
    logs = declarations "Logs that the program pushes with OTLP or writes to a file, by names of your choice. The journal of the source's units is collected without a declaration." {
      format = format ["otlp" "text"] "otlp";
      file = mkOption {
        # Directly in the service's runtime, state, cache or logs directory:
        # only root can replace the one component between it and the root's
        # directory, so a link there cannot lead the follower elsewhere.
        type = types.nullOr (types.strMatching "/(run|var/lib|var/cache|var/log)/${component}/${component}");
        default = null;
        example = "/var/log/shop/access.log";
        description = ''
          A log file of format `text` that the program writes in place of
          its standard output, directly in its runtime, state, cache or logs
          directory, by its path on the machine. While the machine collects,
          a unit of the machine follows it and writes each line that it
          gains to the journal as the source's, with the declaration's name
          as `SYSLOG_IDENTIFIER`: the lines go wherever the source's journal
          goes. The unit follows the file when it is renamed and replaced or
          truncated, and waits for a file that does not exist yet; of a file
          that is there when the unit first starts, it reads what is written
          from then on, and it keeps its position over restarts and reboots.
          It reads only a regular file of the owner of its directory, in a
          directory that nobody else may change, and cuts a line at 48 KiB.
          The lines are kept twice on the machine, in the file and in the
          journal, with the time at which they were read and priority info,
          and journald limits their rate apart from the program's own
          output. The unit's own messages, such as why it does not read the
          file, have priority notice or warning.
        '';
      };
    };
    journal.stages = mkOption {
      type = types.listOf (types.attrsOf json);
      default = [];
      example = [
        {
          "stage.replace" = {
            expression = "password=(\\S+)";
            replace = "redacted";
          };
        }
      ];
      description = ''
        Stages of Alloy's `loki.process` that the collector applies, in
        this order, to the entries of the source's journal before any sink
        receives them: the lines of its declared log files too, but not the
        logs that a program pushes with OTLP. Each entry of the list is a
        stage by its name with its arguments. The stages inside a
        `stage.match` are in its body, which is a list of attribute sets
        where their order matters. A source takes the stages that change
        a line or its time, or drop the entry:
        ${lib.concatMapStringsSep ", " (stage: "`${stage}`") journalStages}.
        The collector's build loads the stages, which checks their
        arguments.
      '';
    };
    metrics = declarations "Metrics of the source, by names of your choice." {
      format = format ["otlp" "prometheus"] "otlp";
      tcp = mkOption {
        type = types.nullOr (tcp unit {
          path = mkOption {
            type = types.strMatching "/[^[:space:]?#]*";
            default = "/metrics";
            description = "HTTP path of the metrics.";
          };
          interval = mkOption {
            type = top.idr-lib.types.timeSpan;
            default = "60s";
            example = "15s";
            description = "Time between two scrapes, at least 1s.";
          };
        });
        default = null;
        description = "Where the collector pulls metrics of format `prometheus` over HTTP.";
      };
      file = mkOption {
        # Directly in the service's runtime, state or cache directory: only
        # root can replace the one component between it and the root's
        # directory, so a link there cannot lead the copy elsewhere.
        type = types.nullOr (types.strMatching "/(run|var/lib|var/cache)/${component}/${component}\\.prom");
        default = null;
        example = "/run/shop/metrics.prom";
        description = "A file of metrics of format `prometheus`, in the text format, that the program keeps up to date directly in its runtime, state or cache directory. Root copies it for the collector every 10 seconds with its modification time, which tells how old it is; a file that is no regular file, or of 64 MiB or more, is not copied.";
      };
    };
    traces = declarations "Traces that the program pushes with OTLP, by names of your choice." {
      format = format ["otlp"] "otlp";
    };
    profiles = declarations "Profiles of the source, by names of your choice." {
      format = format ["pprof" "pyroscope"] "pprof";
      tcp = mkOption {
        type = types.nullOr (tcp unit {});
        default = null;
        description = "Where the collector pulls profiles of format `pprof` over HTTP.";
      };
    };
    otlp = {
      grpcPort = mkOption {
        type = port;
        default = 4317;
        description = "Port of `otlp.grpc` in a network namespace of the source's own. Choose another one where the program itself listens on the default.";
      };
      httpPort = mkOption {
        type = port;
        default = 4318;
        description = "Port of `otlp.http` in a network namespace of the source's own.";
      };
    };
    pyroscope.port = mkOption {
      type = port;
      default = 4040;
      description = "Port of `pyroscope.address` in a network namespace of the source's own. Choose another one where the program itself listens on the default.";
    };
    beyla = {
      enable = mkOption {
        type = types.bool;
        default = false;
        example = true;
        description = ''
          Whether Grafana Beyla traces the requests that the source's
          processes serve and send, and measures their rate, errors and
          duration, with eBPF, on x86_64 and aarch64. The spans and the
          metrics are the source's traces and metrics, which its routes
          take. A span continues the trace of the request's `traceparent`
          header; Beyla adds none to the requests that the processes send.
          The collector's `idr.alloy.beyla` holds Beyla's other settings.
        '';
      };
      instrument = mkOption {
        type = types.listOf (types.attrsOf json);
        default = [];
        example = lib.literalExpression ''[{exe_path = "*/bin/orders";}]'';
        description = ''
          Which processes Beyla instruments, as entries of
          [`discovery.instrument`](https://grafana.com/docs/beyla/latest/configure/service-discovery/)
          in Beyla's configuration. A selector can
          match processes of other sources: what Beyla records of a
          process belongs to the source of the process's unit, and the
          collector drops it unless that source enables Beyla. A new
          process is attributed once the collector finds it, within 10
          seconds; what Beyla records of it before then is dropped.
        '';
      };
    };
    alerts = mkOption {
      type = types.attrsOf group;
      default = {};
      example = lib.literalExpression ''
        {
          shop.rules.ShopDown = {
            expr = '''up{source="shop"} == 0''';
            for = "5m";
            labels.severity = "page";
          };
        }
      '';
      description = ''
        Groups of alerting rules by names of letters, digits, `_` and `-`,
        beginning with a letter. The collector takes each group to the
        ruler of every backend that receives, from this source, the signal
        that the group queries, with the source's name as the group's
        namespace. A rule sees every series of its backend's tenant, other
        sources' too.
      '';
    };
    dashboards = mkOption {
      type = types.attrsOf dashboard;
      default = {};
      example = lib.literalExpression ''
        {
          overview = {
            file = ./dashboards/overview.json;
            inputs.metrics.signal = "metrics";
          };
        }
      '';
      description = ''
        Grafana dashboards of the source, by names of letters, digits, `_`
        and `-`, beginning with a letter. A Grafana whose role takes the
        dashboards of the collectors' sinks gets each dashboard whose
        inputs reach the tenants of its data sources, as the dashboard with
        the uid `<source>-<name>`. Machines that declare a source's
        dashboard declare it alike.
      '';
    };
  };

  # The checks of one source's declarations, with messages under `prefix`.
  checks = {
    telemetry,
    prefix,
    unitExists,
  }: let
    each = kind: lib.mapAttrsToList (name: declaration: declaration // {inherit name;}) telemetry.${kind};
    logs = each "logs";
    metrics = each "metrics";
    profiles = each "profiles";
    pulled = lib.filter (declaration: declaration.tcp != null) (metrics ++ profiles);
    names = lib.concatMap (kind: lib.attrNames telemetry.${kind}) ["logs" "metrics" "traces" "profiles"];
    invalidLabels = lib.filter (name: builtins.match "[a-z][a-z0-9_]*" name == null || lib.elem name reserved) (lib.attrNames telemetry.labels);
    list = declarations: lib.concatMapStringsSep ", " (declaration: declaration.name) declarations;
  in [
    {
      assertion = invalidLabels == [];
      message = "${prefix}.labels: names match [a-z][a-z0-9_]* and are none of ${lib.concatStringsSep ", " reserved}: ${lib.concatStringsSep ", " invalidLabels}.";
    }
    {
      assertion = lib.all validName names;
      message = "${prefix}: declarations are named with letters, digits, _ and -, beginning with a letter or digit.";
    }
    (let
      stages = telemetry.journal.stages;
      declared = stagesOf stages;
      # An argument beside the stages would be one of the collector's match.
      stray = lib.filter (name: !(isStage name)) (lib.concatMap lib.attrNames stages);
      refused = lib.subtractLists journalStages (map (stage: stage.name) declared);
    in {
      assertion = stray == [] && refused == [];
      message = "${prefix}.journal.stages takes only ${lib.concatStringsSep ", " journalStages}, each under its name: ${lib.concatStringsSep ", " (lib.unique (stray ++ refused))}.";
    })
    (let
      declared = stagesOf telemetry.journal.stages;
      # `parts` would leave out any other element, such as a list in a list,
      # and its stages with it.
      malformed = lib.filter (stage: !(lib.isAttrs stage.inner || lib.isList stage.inner && lib.all lib.isAttrs stage.inner)) declared;
    in {
      assertion = malformed == [];
      message = "${prefix}.journal.stages: a stage's body is its arguments, or a list of attribute sets: ${lib.concatStringsSep ", " (lib.unique (map (stage: stage.name) malformed))}.";
    })
    {
      assertion = !lib.any (stage: stage.name == "stage.regex" && lib.any (part: part.labels_from_groups or false != false) (parts stage.inner)) (stagesOf telemetry.journal.stages);
      message = "${prefix}.journal.stages: stage.regex takes no labels_from_groups, which would change the labels of the entries.";
    }
    (let
      wrong = lib.filter (declaration: (declaration.format == "text") != (declaration.file != null)) logs;
    in {
      assertion = wrong == [];
      message = "${prefix}.logs: a file takes format text, and format text a file: ${list wrong}.";
    })
    (let
      wrong = lib.filter (declaration: declaration.format == "prometheus" && (declaration.tcp == null) == (declaration.file == null)) metrics;
    in {
      assertion = wrong == [];
      message = "${prefix}.metrics of format prometheus need exactly one of tcp and file: ${list wrong}.";
    })
    (let
      wrong = lib.filter (declaration: declaration.format == "otlp" && (declaration.tcp != null || declaration.file != null)) metrics;
    in {
      assertion = wrong == [];
      message = "${prefix}.metrics of format otlp are pushed by the program and take neither tcp nor file: ${list wrong}.";
    })
    (let
      wrong = lib.filter (declaration: declaration.format == "pprof" && declaration.tcp == null) profiles;
    in {
      assertion = wrong == [];
      message = "${prefix}.profiles of format pprof need tcp: ${list wrong}.";
    })
    (let
      wrong = lib.filter (declaration: declaration.format == "pyroscope" && declaration.tcp != null) profiles;
    in {
      assertion = wrong == [];
      message = "${prefix}.profiles of format pyroscope are pushed by the program and take no tcp: ${list wrong}.";
    })
    (let
      # A zero interval starts, but never scrapes.
      wrong = lib.filter (declaration: declaration.tcp != null && top.idr-lib.seconds declaration.tcp.interval < 1) metrics;
    in {
      assertion = wrong == [];
      message = "${prefix}.metrics.<name>.tcp.interval must be at least 1s: ${list wrong}.";
    })
    (let
      wrong = lib.filter (declaration: !(unitExists declaration.tcp.unit)) pulled;
    in {
      assertion = wrong == [];
      message = "${prefix}: tcp.unit of ${list wrong} names no unit in systemd.services.";
    })
    {
      assertion = telemetry.otlp.grpcPort != telemetry.otlp.httpPort;
      message = "${prefix}.otlp.grpcPort and httpPort must differ.";
    }
    {
      assertion = !(lib.elem telemetry.pyroscope.port [telemetry.otlp.grpcPort telemetry.otlp.httpPort]);
      message = "${prefix}.pyroscope.port must differ from otlp.grpcPort and otlp.httpPort.";
    }
    {
      assertion = !telemetry.beyla.enable || telemetry.beyla.instrument != [];
      message = "${prefix}.beyla.instrument must select the processes that Beyla instruments while beyla.enable is true.";
    }
    (let
      wrong = lib.filter (name: builtins.match "[A-Za-z][A-Za-z0-9_-]*" name == null) (lib.attrNames telemetry.alerts);
    in {
      assertion = wrong == [];
      message = "${prefix}.alerts: groups are named with letters, digits, _ and -, beginning with a letter: ${lib.concatStringsSep ", " wrong}.";
    })
    (let
      wrong = lib.concatLists (lib.mapAttrsToList (group: declared: map (rule: "${group}.${rule}") (lib.filter (rule: builtins.match "[A-Za-z_][A-Za-z0-9_]*" rule == null) (lib.attrNames declared.rules))) telemetry.alerts);
    in {
      assertion = wrong == [];
      message = "${prefix}.alerts: rules are named with letters, digits and _, beginning with a letter or _: ${lib.concatStringsSep ", " wrong}.";
    })
    (let
      # promtool takes names of any characters; the rulers of Mimir and Loki
      # take only these.
      wrong = lib.concatLists (lib.mapAttrsToList (group: declared:
        lib.concatLists (lib.mapAttrsToList (rule: fields:
          lib.concatMap (field: map (name: "${group}.${rule}.${field}.${name}") (lib.filter (name: builtins.match "[A-Za-z_][A-Za-z0-9_]*" name == null) (lib.attrNames fields.${field}))) ["labels" "annotations"])
        declared.rules))
      telemetry.alerts);
    in {
      assertion = wrong == [];
      message = "${prefix}.alerts: labels and annotations are named with letters, digits and _, beginning with a letter or _: ${lib.concatStringsSep ", " wrong}.";
    })
    (let
      wrong = lib.attrNames (lib.filterAttrs (_: declared: declared.language != "promql" && declared.tests != []) telemetry.alerts);
    in {
      assertion = wrong == [];
      message = "${prefix}.alerts: only groups in promql have tests: ${lib.concatStringsSep ", " wrong}.";
    })
    (let
      wrong = lib.filter (name: builtins.match "[A-Za-z][A-Za-z0-9_-]*" name == null) (lib.attrNames telemetry.dashboards);
    in {
      assertion = wrong == [];
      message = "${prefix}.dashboards: dashboards are named with letters, digits, _ and -, beginning with a letter: ${lib.concatStringsSep ", " wrong}.";
    })
    (let
      wrong = lib.concatLists (lib.mapAttrsToList (name: dashboard:
        map (input: "${name}.${input}") (lib.filter (input: builtins.match "[A-Za-z_][A-Za-z0-9_]*" input == null || input == dashboard.sourceVariable) (lib.attrNames dashboard.inputs))
        ++ lib.optional (dashboard.sourceVariable != null && builtins.match "[A-Za-z_][A-Za-z0-9_]*" dashboard.sourceVariable == null) "${name}.sourceVariable")
      telemetry.dashboards);
    in {
      assertion = wrong == [];
      message = "${prefix}.dashboards: inputs and sourceVariable name variables of letters, digits and _, beginning with a letter or _, and distinct from each other: ${lib.concatStringsSep ", " wrong}.";
    })
    (let
      wrong = lib.attrNames (lib.filterAttrs (_: dashboard: dashboard.enable && dashboard.inputs == {}) telemetry.dashboards);
    in {
      assertion = wrong == [];
      message = "${prefix}.dashboards: a dashboard reaches Grafana through its inputs, and these have none: ${lib.concatStringsSep ", " wrong}.";
    })
  ];
}
