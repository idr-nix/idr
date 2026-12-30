# A sink of the collector: the port of a backend on the mesh, and the module
# that the backend's service imports, or the URL of one outside the mesh.
{
  top,
  lib,
}: {
  # The collector's mesh ID, null when the collector runs outside the mesh.
  meshId,
  collector,
  # The mesh ID of the collector's link to another cluster, by the cluster.
  linkId,
  # The prefix of a cluster on the collector's machine, of the collector's
  # own for null; null for a cluster that the machine does not declare.
  prefixOf,
  # The collector's machine, for messages.
  machine,
  # The names of the labels that the backend indexes for a loki sink, by
  # the sink's name.
  lokiLabels,
  # The alert groups that the backend's ruler evaluates, by the sink's name.
  alertsTo,
  # The sources whose signals reach the sink, by the sink's name.
  receivedBy,
}: {
  name,
  config,
  ...
}: let
  inherit (lib) mkOption types;
  sink = config;
  # The service that connects to the backend: the collector, or its link to
  # the backend's cluster.
  peer =
    if meshId == null || sink.cluster == null
    then meshId
    else linkId sink.cluster;
  ports = {
    loki = 3100;
    mimir = 8080;
    tempo = 4317;
    pyroscope = 4040;
    otlp = 4318;
  };
  # What the backend reads from each machine's collector.
  collected =
    lib.optionalAttrs (sink.kind != "pyroscope") {buffers = [(top.idr-lib.seconds sink.buffer)];}
    // lib.optionalAttrs (sink.kind == "loki") {labels = lokiLabels name;};
  # Each machine sets the groups of its sources, which the ruler merges
  # group by group: replicas of a source declare theirs alike.
  rules = readsRules: let
    groups = alertsTo name;
    # Node metrics alone need no file-backed ruler. Preserve Mimir's
    # conflict check for customizations and other declared rules.
    defaults = import ./host-alerts.nix;
    onlyDefaults =
      lib.attrNames groups
      == ["host"]
      && lib.all (group:
        !(group ? interval)
        && lib.all (rule: removeAttrs rule ["alert"] == (defaults.${group.name}.${rule.alert} or null)) group.rules)
      (lib.attrValues groups.host);
  in
    lib.optionalAttrs (groups != {} && (readsRules || !onlyDefaults)) {${sink.tenant} = groups;};
  heartbeat = lib.optionalAttrs (sink.kind == "mimir" && sink.id != null && lib.elem "metrics" ((receivedBy name).${collector} or [])) {
    ${sink.tenant}.${collector}."idr-alloy-heartbeat-${machine}".rules = [
      {
        alert = "IdrAlloyCollectorMissing";
        expr = ''absent_over_time(up{source=${builtins.toJSON collector},machine=${builtins.toJSON machine},endpoint="alloy"}[5m])'';
        for = "5m";
        annotations.summary = "Mimir has stopped receiving the heartbeat of {{ $labels.source }} on {{ $labels.machine }}.";
      }
    ];
  };
in {
  options = {
    kind = mkOption {
      type = types.enum ["loki" "mimir" "tempo" "pyroscope" "otlp"];
      description = ''
        What the backend takes, which tells the signals that the sink
        takes: logs for `loki`, metrics for `mimir`, traces for `tempo`,
        profiles for `pyroscope`, and logs, metrics and traces for `otlp`,
        an OTLP/HTTP endpoint. Metrics that programs push with OTLP reach an
        `otlp` sink with their types. Those that the collector scrapes reach
        it as Alloy turns Prometheus metrics into OTLP, without their types
        unless `keepMetricTypes` is set: counters, and histograms and
        summaries other than native histograms, arrive as gauges.
      '';
    };
    keepMetricTypes = mkOption {
      type = types.bool;
      default = false;
      example = true;
      description = ''
        Whether the metrics that the collector scrapes reach this `otlp`
        sink with their types: counters as monotonic sums, histograms and
        summaries as such. Every scrape of the collector then passes the
        types on with Alloy's `honor_metadata`, so every `otlp` sink gets
        them. `honor_metadata` is experimental and needs
        `stabilityLevel = "experimental"`, at which Alloy permits
        experimental components, arguments and functions. Its documentation
        warns that this level may also enable experimental behaviour in
        generally available components. A scrape takes `honor_metadata`
        only when it starts, so a deployment that sets this on the
        collector's first sink, or clears it on the last, restarts the
        collector.
      '';
    };
    id = mkOption {
      type = types.nullOr (types.strMatching "[0-9a-f]{12}");
      default = null;
      example = "10c100000001";
      description = "Mesh ID of the backend's service, or of its gateway (`idr.<kind>.gateway.id`) when it has one, for a backend on the mesh; null for one outside it, at `url`. Sinks that share it, such as two tenants of one backend, also share `kind`, `psk` and `cluster`.";
    };
    url = mkOption {
      # Without credentials, which would enter the store.
      type = types.nullOr (types.strMatching "https?://(\\[[0-9A-Fa-f:.]+]|[^]@:/?#[]+)(:[0-9]{1,5})?([/?#].*)?");
      default = null;
      example = "https://otlp-gateway-prod-eu-west-0.grafana.net/otlp";
      description = ''
        URL of a backend outside the mesh, in place of `id`. It stands
        where a sink with `id` has `http://<id>.mesh:<port>`, to which the
        collector adds the paths of the backend's API, such as
        `/loki/api/v1/push`, and the OTLP exporter `/v1/logs`, `/v1/metrics`
        and `/v1/traces`. For `mimir` it is the whole remote-write URL,
        whose path differs between backends, such as Grafana Cloud's
        `/api/prom/push`. Such a sink has no `module`: its backend learns
        nothing of the collectors and gets no alert groups. The collector
        reaches it through `egressGateway`, or else directly, which needs
        a direct route in `idr.network.links.physical.routes`
        for the URL's port.
      '';
    };
    egressGateway = mkOption {
      type = types.nullOr types.str;
      default = null;
      example = "outbound";
      description = ''
        Name in the collector's `idr.envoy.gateways` of the egress gateway
        whose forward proxy takes the requests to `url`. The sink adds the
        URL's host, which must be a DNS name, to the entry's
        `egress.forwardProxy.hostnames`, and its port if it is not the
        scheme's own, so the entry needs only `id` and `psk`. The forward
        proxy reaches only the hosts that it lists. It decrypts HTTPS with
        the gateway's CA, which the collector trusts. A collector whose
        sinks use a gateway must not have direct routes through physical.
      '';
    };
    auth = {
      basic = mkOption {
        type = types.nullOr (types.submodule {
          options = {
            username = mkOption {
              type = types.str;
              example = "123456";
              description = "User name, such as the instance ID of a Grafana Cloud stack.";
            };
            password = mkOption {
              type = top.idr-lib.types.secret;
              example = lib.literalExpression ''{sopsFile = ./alloy.enc.json; key = "cloud-token";}'';
              description = "Password, such as a Grafana Cloud access policy token. Alloy reads its file again when it changes.";
            };
          };
        });
        default = null;
        description = "Basic authentication with the backend outside the mesh; at most one of `basic` and `bearer`.";
      };
      bearer = mkOption {
        type = types.nullOr top.idr-lib.types.secret;
        default = null;
        example = lib.literalExpression ''{sopsFile = ./alloy.enc.json; key = "logs-token";}'';
        description = "Bearer token for the backend outside the mesh. Alloy reads its file again when it changes.";
      };
    };
    cluster = mkOption {
      type = types.nullOr types.str;
      default = null;
      example = "beta";
      description = ''
        The machine's `idr.mesh.etcd` cluster that the backend's service
        registers in, if it is not the collector's; null for the collector's
        own. For each other cluster of its sinks, the collector has a
        sub-service `link-<cluster>`, a mesh service in that cluster that it
        is linked to on the machine. The link forwards the collector's
        connections to the sinks there, which needs Linux 6.17 or later, and
        the backends see them as coming from it.
      '';
    };
    psk = mkOption {
      type = types.nullOr top.idr-lib.types.secretSource;
      default = null;
      description = "Source of the mesh PSK shared by the collector and the backend, for a sink with `id`. Both machines read it.";
    };
    port = mkOption {
      type = types.port;
      default = ports.${sink.kind};
      defaultText = lib.literalMD "3100 for `loki`, 8080 for `mimir`, 4317 for `tempo`, 4040 for `pyroscope` and 4318 for `otlp`";
      description = "The port of a backend on the mesh that takes the signal: the HTTP port of Loki, Mimir and Pyroscope, Tempo's OTLP gRPC port, and the OTLP/HTTP port of an `otlp` backend. A backend's gateway takes each tenant on a port of its own, which the sinks of that tenant name.";
    };
    tenant = mkOption {
      # As the backends accept tenant IDs.
      type = types.nullOr (types.strMatching "[A-Za-z0-9!._*'()-]{1,150}");
      default =
        if sink.url == null
        then "anonymous"
        else null;
      defaultText = lib.literalMD "`\"anonymous\"` for a sink with `id`, null for one with `url`";
      description = "The backend's tenant that the signal goes to, sent as `X-Scope-OrgID`; none when null. A backend on the mesh needs one.";
    };
    buffer = mkOption {
      type = top.idr-lib.types.timeSpan;
      default = "6h";
      example = "24h";
      description = ''
        How old the data may be that the sink still takes after an outage, at
        least 1m. With `loki`, the collector reads the journal up to this far
        back when it starts, and when a deployment changes the machine's
        sources, their units or the routes, as far as journald still holds
        the entries; in between, it waits for the backend as long as
        journald holds them. With `mimir`, a write-ahead log keeps the
        samples this long while the collector runs; a restart of the
        collector, or a change of the sink, drops those not sent yet. With
        `tempo`, the backend still finds spans that arrive this late by a
        search over their time. The backend's module takes the largest
        buffer of the machines that send to it. An `otlp` sink takes the
        journal from this far back, and holds everything else in its queue.
        `pyroscope` does not use it: profiles are retried for seconds, then
        dropped.
      '';
    };
    queueIdentity = mkOption {
      type = types.nullOr types.str;
      default = null;
      example = "cloud-stack-production";
      description = "Stable, public identity of the account behind an external endpoint when its URL and tenant do not identify the account. Change it when moving the sink to another account. Keep it during credential rotation.";
    };
    destinationLabel = mkOption {
      type = types.str;
      readOnly = true;
      default = let
        # Buffered data belongs to the destination configured when Alloy queues it.
        destination = builtins.toJSON {
          inherit (sink) kind id cluster tenant queueIdentity;
          address =
            if sink.url == null
            then "http://${toString sink.id}.mesh:${toString sink.port}"
            else sink.url;
        };
        digest = builtins.substring 0 16 (builtins.hashString "sha256" destination);
      in "k_${top.idr-lib.alloy.componentIdentifier name}_${digest}";
      defaultText = lib.literalMD "the sink label with a hash of the destination";
      description = "Label of the generated `prometheus.remote_write` or `otelcol.storage.file` component that holds buffered data for this destination.";
    };
    queueSize = mkOption {
      type = top.idr-lib.types.byteSize;
      default = "512MiB";
      description = "Size of the queue on disk that holds, while the backend is down, the traces of a `tempo` sink, the logs that programs push with OTLP to a `loki` sink, and everything that an `otlp` sink takes, with a queue of this size for each of logs, metrics and traces, across restarts of the collector. When it is full, the newest data is dropped. `mimir` and `pyroscope` do not use it.";
    };
    received = mkOption {
      type = types.attrsOf (types.listOf types.str);
      readOnly = true;
      default = receivedBy name;
      defaultText = lib.literalMD "set from the routes";
      description = ''
        The sources of the machine whose signals reach the sink, by name,
        each with the signals of the sink's kind that the routes take here.
        A Grafana's role reads it through `top.idr-lib.alloy.dashboards`.
      '';
    };
    module = mkOption {
      type = types.deferredModule;
      readOnly = true;
      description = ''
        Module that the service of a backend on the mesh imports: it declares
        the collectors, or their link for a sink in another cluster, as a
        mesh peer with the PSK, which reaches `port`. Of Loki, Mimir and
        Pyroscope, that port is the application's whole HTTP API, without
        authentication: every machine that runs the collector could query
        every tenant and call the administrative endpoints. A backend with
        a gateway, which the sink names, takes the collectors as peers of the
        gateway instead, which reach only the pushes to the sink's tenant on
        `port`. The module also tells the backend what this
        machine sends, and gives the ruler of Loki and Mimir the alert
        groups of the sources whose signal reaches it, so the backend imports
        the module of every machine that runs the collector:
        `top.idr-lib.alloy.sinkModules` gives them. A sink with `url` has
        none to import.
      '';
    };
  };

  # What comes from the machine's sources is an option value or under mkIf,
  # never in the structure around attributes: the backend's machine may run
  # the collector too, and its sources include the backend's service.
  config.module = {
    config,
    options,
    ...
  }: let
    target = config.idr.mesh;
    prefix = prefixOf sink.cluster;
    # A backend can take the collectors through a gateway of its own, which
    # the sink then names.
    gatewayId =
      if options ? idr.${sink.kind}.gateway.id
      then config.idr.${sink.kind}.gateway.id
      else null;
    direct = target.id == sink.id;
    gated = gatewayId != null && gatewayId == sink.id;
    selected = meshId != null && sink.id != null && (direct || gated) && prefix != null && target.ipv6Prefix == prefix;
    imported = "The service with mesh ID ${toString target.id} in mesh ${toString target.ipv6Prefix} imports idr.alloy.sinks.${name}.module of the collector ${
      if meshId == null
      then collector
      else meshId
    } on ${machine}";
  in {
    _file = "idr.alloy.sinks.${name} of ${machine}";
    imports =
      [top.self.modules.service.mesh]
      ++ lib.optional (sink.kind != "otlp") (lib.modules.importApply ./gateway.nix {
        inherit top;
        inherit (sink) kind;
      });
    config = lib.mkMerge [
      {
        assertions = [
          {
            assertion = selected;
            message =
              if meshId == null
              then "idr.alloy.sinks.${name}.module of ${machine} requires a collector on the mesh."
              else if sink.url != null
              then "${imported}, whose backend is outside the mesh, at ${sink.url}: a sink with url has no module to import."
              else "${imported}, whose id is ${toString sink.id} in mesh ${toString prefix}.";
          }
          {
            assertion = !(direct && gatewayId != null);
            message = "${imported}, which names the backend, but the backend takes the collectors only through its gateway: give the sink the gateway's id, ${toString gatewayId}.";
          }
        ];
      }
      (lib.mkIf (selected && direct) {
        idr.mesh.peers.${peer} = {
          inherit (sink) psk;
          inbound."alloy-${toString sink.port}" = {
            proto = "tcp";
            inherit (sink) port;
          };
        };
      })
      (lib.optionalAttrs (options ? idr.${sink.kind}.gateway.id) (lib.mkIf (selected && gated) {
        idr.${sink.kind}.gateway.collectors.${peer} = {
          inherit (sink) psk;
          listeners = [{inherit (sink) port tenant;}];
        };
      }))
      (lib.optionalAttrs (options ? idr.${sink.kind}.collectors) (lib.mkIf selected {
        idr.${sink.kind}.collectors.${meshId} = collected // {ports = lib.optional direct sink.port;};
      }))
      (lib.optionalAttrs (options ? idr.${sink.kind}.rules) (lib.mkIf selected {
        idr.${sink.kind}.rules = lib.mkMerge [(rules (config.idr.${sink.kind}.readsRules or true)) heartbeat];
      }))
    ];
  };
}
