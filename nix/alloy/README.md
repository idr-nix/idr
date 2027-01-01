## Alloy

Run [Grafana Alloy](https://grafana.com/oss/alloy-opentelemetry-collector/)
as the telemetry collector of each machine. It collects what the machine's
[sources](../telemetry/README.md) emit. It sends each signal to the backends
that the routes choose:

- Logs go to [Loki](../loki/README.md).
- Metrics go to [Mimir](../mimir/README.md).
- Traces go to [Tempo](../tempo/README.md).
- Profiles go to [Pyroscope](../pyroscope/README.md).
- Any of them can go to [backends outside the mesh](#sinks-outside-the-mesh),
  such as Grafana Cloud.

Import `modules.service.alloy` into one modular service of the machine. On
the [IDR service mesh](../mesh/README.md), a role gives it one mesh ID for
the whole fleet. Every machine's collector is a
replica of one mesh service. Its only peers are the backends, its
[links to other clusters](#sinks-in-other-clusters) and the egress gateways to
backends outside the mesh. Alloy writes its own configuration from the
sources, sinks and routes. Nothing reaches it from the mesh.

### A collector on every machine

The `monitoring` role runs the collector `alloy` on each machine that enables
the role. It has one sink of each kind, and every signal of every source goes
to the sink of its kind. The role declares the collector's mesh ID in its
[metadata](../../docs/mk-role.md#role-metadata). The sinks name the
[gateways of the backends](#backends) by the IDs that the backends' roles
declare.

```nix
# nix/role/monitoring/flake-module.nix
idr.meta.roles.monitoring.alloyId = "a110c0000001";
```

```nix
# nix/role/monitoring/nixos-module.nix
top: {config, lib, ...}: let
  meta = top.self.idr.meta.roles.monitoring;
  cfg = config.idr.roles.${meta.name};
  roles = top.self.idr.meta.roles;
  psk = key: {sopsFile = ./. + "/${key}-psk.enc.json"; inherit key; generate.wireguard.psk = true;};
in {
  key = toString ./nixos-module.nix;
  options.idr.roles.${meta.name}.enable = lib.mkEnableOption "the collector role";

  config = lib.mkIf cfg.enable {
    system.services."alloy-${meta.id}" = {
      imports = [top.inputs.idr.modules.service.alloy];
      idr.mesh.id = meta.alloyId;
      idr.alloy = {
        sinks = {
          logs = {kind = "loki"; id = roles.logs.lokiGatewayId; psk = psk "loki";};
          metrics = {kind = "mimir"; id = roles.metrics.mimirGatewayId; psk = psk "mimir";};
          traces = {kind = "tempo"; id = roles.traces.tempoGatewayId; psk = psk "tempo";};
          profiles = {kind = "pyroscope"; id = roles.profiles.pyroscopeGatewayId; psk = psk "pyroscope";};
        };
        routes = [
          {to = ["logs" "metrics" "traces" "profiles"];}
        ];
      };
    };
  };
}
```

Each machine sets
`idr.roles.${top.self.idr.meta.roles.monitoring.name}.enable = true`. The
collector also sends:

- The machine's node metrics, as the source `host`.
- Its own metrics, as the collector's source.
- Profiles of every process of the machine, with [eBPF](#ebpf-profiles).

### Routes

A route takes signals of sources, by name and by label, to sinks. The source
of a role's service is named `<service>-<role-id>`. Each sink gets the signal
of its kind. One role sets the routes of every machine:

- A name that a machine lacks selects nothing on that machine.
- A `from` or `signals` that a role computes selects nothing when it is empty.

Logs are the journal of a source's units and the logs that its programs push.
The journal inside a [NixOS container](../preset/README.md#nixos-containers)
of the base preset goes to the source that claims `container@<name>.service`
by its exact unit name. The collector reads each container's own journal
directory.

In this example, the logs of `workload-1` and `workload-2` go to one Loki, and
those of `workload-1` and `workload-3` to another. The role `apps` runs these
workloads, and the roles `logs-alpha` and `logs-beta` the two Lokis. The
metrics and traces of the team `shop` go to Mimir and Tempo, excluding the
batch jobs of its role `shop`.
This `idr.alloy` replaces the one above.

```nix
# nix/role/monitoring/nixos-module.nix, in the alloy service
idr.alloy = {
  sinks = {
    loki-alpha = {kind = "loki"; id = roles.logs-alpha.lokiGatewayId; psk = psk "loki-alpha";};
    loki-beta = {kind = "loki"; id = roles.logs-beta.lokiGatewayId; psk = psk "loki-beta"; tenant = "beta";};
    metrics = {kind = "mimir"; id = roles.metrics.mimirGatewayId; psk = psk "mimir";};
    traces = {kind = "tempo"; id = roles.traces.tempoGatewayId; psk = psk "tempo";};
  };
  routes = [
    {from = ["workload-1-${roles.apps.id}" "workload-2-${roles.apps.id}"]; signals = ["logs"]; to = ["loki-alpha"];}
    {from = ["workload-1-${roles.apps.id}" "workload-3-${roles.apps.id}"]; signals = ["logs"]; to = ["loki-beta"];}
    {match.team = "shop"; except = ["shop-batch-${roles.shop.id}"]; signals = ["metrics" "traces"]; to = ["metrics" "traces"];}
    {from = ["host" "kernel" "audit" "unattributed"]; signals = ["logs"]; to = ["loki-alpha"];}
    # What the routes above leave out is dropped on purpose.
    {to = [];}
  ];
};
```

A route that names its sources leaves out all the others. This includes the
implicit sources `host`, `kernel`, `audit` and `unattributed`, and a
sub-service, which is a source of its own. A program whose pushed signal goes
nowhere sees its exports fail.

### What arrives

Every signal carries `machine`, the host name, and `source`, the source's
name, with the machine's and the source's labels. The collector sets them,
whatever the program sends. Correlate signals on `machine` and `source`.

| Signal | Also |
|---|---|
| Logs of the journal | `service_name` and `job = "journal"`, or `job = "container@<name>"` from the journal inside a NixOS container. The unit, `level`, `pid` and `syslog_identifier` are structured metadata. |
| Logs pushed with OTLP | `service_name`. The program's own `service.name`, and its other resource attributes without a dot in their names, as `<name>.sender`. |
| Metrics | `job`, the source, and `instance`, the machine. `endpoint`: the name of a pulled declaration, `files` for metrics files, and none for OTLP. The program's own `job` and `instance` as `exported_job` and `exported_instance`. |
| Traces | `service.name` is the source's name when the program set none, or set the SDK's `unknown_service`. |
| Profiles | `service_name`, `job` and `instance` |

The machine's node metrics have `source = "host"` and `endpoint = "node"`.
The collector's own metrics have `endpoint = "alloy"`. Profiles that a program
pushes with a Pyroscope SDK reach a receiver of its source's own. So the
labels that the program sends cannot name another source.

### eBPF profiles

The collector profiles every process of the machine with eBPF, on x86_64
and aarch64. It does this while a route takes the profiles of a source to a
`pyroscope` sink:

- A second Alloy, the unit `alloy-<role-id>-ebpf` of the collector's service,
  samples the stack of each process 19 times a second.
- It reads native code, and the runtimes of Python, Java, Node.js, Ruby, PHP,
  Perl, .NET and Go.
- Every 15 seconds it sends a CPU profile of each process to the collector.
- The profiler finds new processes every 10 seconds. A process that ends
  sooner is not profiled.

The collector gives each process the source that claims its unit, as it does
for the journal. A process of a unit that no source claims belongs to `host`.
A process outside every unit, such as a kernel thread, belongs to `kernel`.
The routes then take these profiles as those that the source declares.

These CPU profiles have the type and labels of those that a program serves
itself. So the collector pulls no CPU profile from a source's `pprof`
endpoints. A program that pushes its own CPU profiles with a Pyroscope SDK
counts its CPU time twice. Turn one of the two off.

Upstream states an overhead of up to 1 % of the CPUs and 250 MB of memory.
The symbols of the programs fill a cache in
`/var/cache/alloy-<role-id>-ebpf`. The profiler runs as root, with the
capabilities to load eBPF programs and to read the memory and files of every
process. The collector, which parses what the sources send, keeps none of
these capabilities.

The profiler reads the kernel's symbols, which
`boot.kernel.sysctl."kernel.kptr_restrict" = 2` hides, so the machine keeps
NixOS's value 1. The profiler's UI, health and own metrics are on
`127.0.0.1:9098` in the collector's namespace. The collector sends its metrics
with `endpoint = "ebpf"`, and its journal goes to the collector's source.

Turn it off on every machine of the role:

```nix
# nix/role/monitoring/nixos-module.nix, in the alloy service
idr.alloy.ebpf.enable = false;
```

### eBPF instrumentation

[Grafana Beyla](https://grafana.com/docs/beyla/latest/) traces the HTTP and
gRPC requests of a program, and measures their rate, errors and duration,
with eBPF. The program needs no change. A source turns it on and selects its
processes with [`idr.telemetry.beyla`](../telemetry/README.md#a-modular-service).
The spans and metrics are the source's traces and metrics, and the routes
take them.

Beyla runs on x86_64 and aarch64, while a route takes the traces or metrics
of such a source to a sink:

- The unit `alloy-<role-id>-beyla` of the collector's service runs Beyla for
  every source of the machine.
- It holds about 90 MB of memory, most of it its eBPF maps.
- A change of the selectors or of `idr.alloy.beyla.settings` restarts it.
  The collector and the eBPF profiler keep running. It also restarts with
  the collector, and turning it on or off restarts the collector.

The collector gives what Beyla records of a process to the source that claims
the process's unit, as it does for eBPF profiles. It drops it unless that
source enables Beyla. So a selector that matches the processes of other
sources takes nothing from them. A program cannot name another source, not
even with `OTEL_RESOURCE_ATTRIBUTES`.

A span of a request continues the trace of the request's `traceparent`
header. Beyla adds no header to the requests that a program sends: the
program passes the trace on itself, or the next service starts a new trace.
Beyla also traces programs that send their own spans, so a trace can hold the
spans of both.

- Spans have the program's `service.name`: its executable's name, or
  `OTEL_SERVICE_NAME`. Their `service.instance.id` is `<machine>:<pid>`.
- Metrics have `endpoint = "beyla"`. The program's name is `exported_job`,
  and `<machine>:<pid>` is `exported_instance`.

Grafana gets a **Beyla requests** dashboard for each source whose metrics it
can read through the collectors' dashboard declarations. The dashboard shows
HTTP request rate, 5xx responses and p95 duration, by server port.

Beyla's settings apply to every source of the machine. They are Beyla's
[configuration](https://grafana.com/docs/beyla/latest/configure/options/).
By default, its eBPF maps hold 7,500 concurrent requests; above that, Beyla
loses spans or their parents. Each step of the scale factor doubles or halves
the maps and their memory. `goMemoryLimit` sets Beyla's `GOMEMLIMIT`:

```nix
# nix/role/monitoring/nixos-module.nix, in the alloy service
idr.alloy.beyla = {
  settings = {
    metrics.features = ["application" "application_service_graph"];
    otel_traces_export.sampler = {name = "traceidratio"; arg = "0.1";};
    ebpf.maps_config.global_scale_factor = 0; # 30,000 concurrent requests
  };
  goMemoryLimit = "100MiB";
};
```

Beyla runs as root, with the capabilities to load eBPF programs and to read
the memory and files of every process. It also opens a packet socket, which
the mesh denies to its other workloads. Its journal logs
`instrumenting process` for each executable that it instruments. The
collector sends Beyla's own metrics with `endpoint = "beyla"`, and its journal
goes to the collector's source. Route the collector's own metrics to Mimir
for `IdrAlloyTargetDown` to report a sustained failure of the Beyla scrape and
`IdrAlloyBeylaFrequentlyRestarted` to report repeated automatic restarts.

### Backends

A backend's service imports the sink module of every machine that runs the
collector. `top.idr-lib.alloy.sinkModules` gives them, by the collector's
service and the sink's name:

```nix
# nix/role/logs/nixos-module.nix, in the loki service
imports =
  [top.inputs.idr.modules.service.loki]
  ++ top.idr-lib.alloy.sinkModules {service = "alloy-${top.self.idr.meta.roles.monitoring.id}"; sink = "logs";} top.self.nixosConfigurations;
idr.mesh.id = meta.lokiId;
idr.loki.gateway.id = meta.lokiGatewayId;
```

Each module makes the collectors a peer of the backend, or of its gateway,
with the sink's PSK. The peer reaches the sink's port. The module also tells
the backend what its machine sends.

- One machine's module already lets every machine send. So a machine left out
  shows no error, and the backend lacks what only that machine declares.
- The build of the backend's machine evaluates every machine passed to
  `sinkModules`.
- A role can give the sink another backend on some machines, such as one per
  environment. Then pass only the machines whose sink names this backend or
  its gateway. The module of any other machine fails the backend's
  evaluation. `sinkModules` takes an `id` that selects those machines.

With `gateway.id`, the backend takes the collectors only through its gateway,
a sub-service linked to each instance:

- The gateway takes only the collectors' pushes, each on the sink's port.
- It accepts a push only when its tenant matches the port's tenant. A
  collector retries when its deployment and the gateway's disagree.
- The sinks name the gateway's ID. The tenants of one backend each need a
  port of their own.

Without the gateway, the port of Loki, Mimir and Pyroscope serves the
application's whole API, without authentication, to every machine that runs
the collector.

### Sinks in other clusters

A sink can be a backend of another
[mesh cluster](../mesh/README.md#several-clusters), such as one of another
project. In this example, the machines of the `monitoring` role run workloads
of the projects alpha and beta. Their collector registers in alpha's cluster,
the machines' default. It sends the logs of beta's sources to beta's Loki, in
the cluster `beta`, and everything else to alpha's. Beta's project declares
the mesh ID of its Loki:

```nix
# beta's nix/role/logs/flake-module.nix
idr.meta.roles.logs.lokiId = "b10c00000001";
```

```nix
# nix/role/monitoring/nixos-module.nix, the whole role in this example
top: {config, lib, ...}: let
  meta = top.self.idr.meta.roles.monitoring;
  cfg = config.idr.roles.${meta.name};
in {
  key = toString ./nixos-module.nix;
  options.idr.roles.${meta.name}.enable = lib.mkEnableOption "the collector role";

  config = lib.mkIf cfg.enable {
    system.services."alloy-${meta.id}" = {
      imports = [top.inputs.idr.modules.service.alloy];
      idr.mesh.id = meta.alloyId;
      idr.alloy = {
        sinks = {
          logs = {
            kind = "loki";
            id = top.self.idr.meta.roles.logs.lokiGatewayId;
            psk = {sopsFile = ./loki-psk.enc.json; key = "loki"; generate.wireguard.psk = true;};
          };
          beta-logs = {
            kind = "loki";
            id = top.inputs.beta.idr.meta.roles.logs.lokiId;
            cluster = "beta";
            psk = {
              sopsFile = ./beta-loki.enc.json;
              key = "psk";
              generate.wireguard.psk = true;
              recipientMachines = [top.inputs.beta.nixosConfigurations.logs-1];
            };
          };
        };
        routes = [
          {match.project = "alpha"; to = ["logs"];}
          {match.project = "beta"; to = ["beta-logs"];}
        ];
      };
    };
  };
}
```

Each machine joins beta's cluster with an etcd user of its own, through a
[local proxy](../etcd/README.md#local-proxy) to beta's etcd. The proxy uses
beta's `caCert` when beta has an authority of its own. Each machine labels its
sources as alpha's:

```nix
# nix/machine/node-1/configuration.nix
top: {...}: {
  # ...
  config = {
    # ...
    idr.mesh = {
      # ...
      defaultEtcd = "alpha";
      etcd.beta = {
        ipv6Prefix = "fd7a:3e19:c204";
        endpoint = "http://beta.etcd.internal:1023";
        username = "mesh-node-1";
        password = {
          sopsFile = ./mesh-etcd-beta.enc.json;
          key = "password";
          recipientMachines = [top.inputs.beta.nixosConfigurations.etcd-1];
        };
      };
    };
    idr.etcd.proxy.beta.endpoints = [{domain = "etcd-1.beta.example.com";}];
    idr.telemetry.labels.project = "alpha";
    idr.roles.${top.self.idr.meta.roles.monitoring.name}.enable = true;
  };
}
```

In beta's project:

- The flake input `alpha` follows beta's IDR, as in
  `inputs.alpha.inputs.idr.follows = "idr"`, and alpha's input `beta` follows
  alpha's.
- A role labels its sources.
- The Loki imports the sink modules of alpha's machines.
- The RBAC machine of the cluster `beta` derives the etcd users of those
  machines too.

```nix
# beta's nix/role/shop/nixos-module.nix, in the shop service
idr.telemetry.labels.project = "beta";

# beta's nix/role/logs/nixos-module.nix, in the loki service
imports =
  [top.inputs.idr.modules.service.loki]
  ++ top.idr-lib.alloy.sinkModules {service = "alloy-${top.inputs.alpha.idr.meta.roles.monitoring.id}"; sink = "beta-logs";} top.inputs.alpha.nixosConfigurations;
idr.mesh.id = meta.lokiId;

# beta's nix/machine/etcd-1/configuration.nix, in config
idr.etcd.clusters.beta.rbac = lib.mkMerge [
  { /* ... */ }
  (top.idr-lib.meshRbac "beta" top.self.nixosConfigurations)
  (top.idr-lib.meshRbac "beta" top.inputs.alpha.nixosConfigurations)
];
```

For each other cluster of its sinks, the collector has a sub-service
`link-<cluster>` in that cluster, here the unit `alloy-<role-id>-link-beta`.
Its mesh ID comes from the collector's ID and the cluster's name. The
collector links to it on the machine, and the link forwards the collector's
connections to the sinks of its cluster:

- The collector sends to `<id>.mesh`, with the ID of beta's Loki, as to any
  sink.
- The backend sees the connections coming from the link, which the sink
  modules make its peer.
- Routes through a link need Linux 6.17 or later.
- While the link is stopped, its cluster's sinks are down for the collector.
- The link is a source of its own, with the machine's labels.

### Sinks outside the mesh

A sink with `url` in place of `id` and `psk` is a backend outside the mesh.
The kind `otlp` takes logs, metrics and traces at one OTLP/HTTP endpoint. The
other kinds take a `url` too, such as the endpoints of Grafana Cloud's Loki,
Mimir, Tempo and Pyroscope. The collector reaches the backend through the
forward proxy of an egress gateway. The sink extends the gateway's grant by
the URL's host. In this example, the `monitoring` role sends everything to
Grafana Cloud's OTLP endpoint through the egress gateway `outbound`:

```nix
# nix/role/monitoring/nixos-module.nix, the whole role in this example
top: {config, lib, ...}: let
  meta = top.self.idr.meta.roles.monitoring;
  cfg = config.idr.roles.${meta.name};
in {
  key = toString ./nixos-module.nix;
  options.idr.roles.${meta.name}.enable = lib.mkEnableOption "the collector role";

  config = lib.mkIf cfg.enable {
    system.services."alloy-${meta.id}" = {
      imports = [top.inputs.idr.modules.service.alloy];
      idr.mesh.id = meta.alloyId;
      idr.envoy.gateways.outbound = {
        id = top.self.idr.meta.roles.egress.egressId;
        psk = {sopsFile = ./egress-psk.enc.json; key = "egress"; generate.wireguard.psk = true;};
      };
      idr.alloy = {
        sinks.cloud = {
          kind = "otlp";
          url = "https://otlp-gateway-prod-eu-west-0.grafana.net/otlp";
          egressGateway = "outbound";
          auth.basic = {
            username = "123456";
            password = {sopsFile = ./monitoring.enc.json; key = "grafana-cloud";};
          };
        };
        routes = [
          {to = ["cloud"];}
        ];
      };
    };
  };
}
```

The `egress` role runs the egress gateway, an Envoy with a
[forward proxy](../envoy/README.md#forward-proxy-for-runtime-destinations).
Every machine's collector has the same mesh ID and grant, so the egress
gateway imports the module of one machine:

```nix
# nix/role/egress/flake-module.nix
idr.meta.roles.egress.egressId = "e9e55e000001";
```

```nix
# nix/role/egress/nixos-module.nix
top: {config, lib, ...}: let
  meta = top.self.idr.meta.roles.egress;
  cfg = config.idr.roles.${meta.name};
in {
  key = toString ./nixos-module.nix;
  options.idr.roles.${meta.name}.enable = lib.mkEnableOption "the egress role";

  config = lib.mkIf cfg.enable {
    system.services."egress-${meta.id}" = {config, ...}: {
      imports = [
        top.inputs.idr.modules.service.envoy
        top.self.nixosConfigurations.node-1.config.system.services."alloy-${top.self.idr.meta.roles.monitoring.id}".idr.envoy.gateways.outbound.module
      ];
      idr.mesh.id = meta.egressId;
      idr.forwardProxy.enable = true;
      idr.secrets.egress-ca = {sopsFile = ./egress-ca.enc.json; key = "passphrase"; generate.password = {};};
      idr.envoy.caSecret = config.idr.secrets.egress-ca;
    };
  };
}
```

- The forward proxy lets the collectors reach
  `otlp-gateway-prod-eu-west-0.grafana.net` on port 443 and nothing else. It
  decrypts their requests with the egress CA, which they trust.
- `auth.basic` or `auth.bearer` take a
  [secret reference or source](../secrets/README.md#secrets-in-module-options).
  Alloy reads it from its file, and reads it again when it changes.
- `url` takes the place of `http://<id>.mesh:<port>`. For `mimir`, it is the
  whole remote-write URL, such as Grafana Cloud's, which ends in
  `/api/prom/push`.
- Without `egressGateway`, the collector connects directly. Use this for
  sinks in the mesh or on a [local link](../network/README.md#connect-two-namespaces).

An `otlp` sink gets the journal as OTLP logs. Their resource is the source's
identity, as for the logs that programs push: `machine`, `source`, the labels,
and `service.name`, the source's name. Its metrics carry what the labels of a
`mimir` sink hold:

- `service.name` and `service.instance.id` are `job` and `instance`, the
  source's name and the host name.
- The data points have the other labels as attributes, `exported_job` and
  `exported_instance` included.

Metrics that programs push with OTLP arrive with their types, and with the
identity on their resource too. Metrics that the collector scrapes arrive as
Alloy turns Prometheus metrics into OTLP, without their types. Counters, and
histograms and summaries other than native histograms, become gauges.
`keepMetricTypes` keeps the types, with an experimental feature of Alloy:

```nix
# nix/role/monitoring/nixos-module.nix, in the alloy service
idr.alloy = {
  stabilityLevel = "experimental";
  sinks.cloud.keepMetricTypes = true;
};
```

Where the backend also takes Prometheus remote write, as Grafana Cloud does, a
`mimir` sink takes scraped metrics as Prometheus does, at the default stability
level. A sink outside the mesh has no module, so its backend gets no alert
groups.

### A collector outside the mesh

Give the collector a [namespace](../network/README.md#place-a-service) of
its own. Only Alloy and its helpers may use it, as every process there can
reach the machine's telemetry endpoints. Omit `idr.mesh.id`, or keep the ID
and set `idr.mesh.enable = false`. Use `url` sinks without `egressGateway`.

This role sends the journal to [Loki](../loki/README.md#a-single-instance-outside-the-mesh)
on the same machine. The link grants Alloy access to Loki's whole HTTP API.

```nix
# In the monitoring role, in place of the alloy service above.
# Here config is the machine's, and roles is top.self.idr.meta.roles.
idr.network.namespaces."alloy-${meta.id}" = {};
idr.network.namespaces."logs-${roles.logs.id}".links."alloy-${meta.id}".inbound.push = {proto = "tcp"; port = 3100;};
idr.telemetry.namespaces.${config.idr.telemetry.unitNamespaces."alloy-${meta.id}.service"}.private = true;
system.services."alloy-${meta.id}" = {
  imports = [top.inputs.idr.modules.service.alloy];
  idr.network.join = "alloy-${meta.id}";
  idr.alloy = {
    sinks.logs = {kind = "loki"; url = "http://logs-${roles.logs.id}.link.idr:3100"; tenant = "anonymous";};
    routes = [{to = ["logs"];}];
  };
};
```

### Alerts

The [alert groups](../telemetry/README.md#alerts) of a source follow the data
that they query:

- A `promql` group goes to the ruler of each `mimir` sink to which the routes
  send the source's metrics.
- A `logql` group goes to each `loki` sink that gets the source's logs, of the
  journal or pushed.

Routes take no alerts of their own. The sink modules carry the groups to the
backends with the other data of each machine. A group reaches its ruler, or
changes there, when the backend's machine is deployed.

A mesh Mimir sink that receives the collector's own metrics also declares
`IdrAlloyCollectorMissing` for that machine. The ruler fires it after about
ten minutes without the collector's self-scrape samples.

With [deployment-managed rules](../mimir/README.md#rules-and-alerts),
each mesh Mimir sink that receives `host` metrics gets these alerts.

- `IdrHostCollectorFailed` names the machine and collector when `cpu`,
  `meminfo`, `filesystem` or `vmstat` reports failure for 10 minutes.
  Alloy can still answer scrapes while one collector fails.
- `IdrFilesystemSpaceLow` fires when less than 15% of a filesystem's space
  remains available to ordinary users for 15 minutes.
- `IdrFilesystemInodesLow` fires when less than 5% of its inodes remain
  free for 15 minutes. Both alerts name the machine and mount point and
  skip read-only mounts, tmpfs and ramfs.
- `IdrFilesystemStatsUnavailable` names the machine and mount point after
  10 minutes of errors reading filesystem statistics. It skips mounts that
  Alloy could never read. To follow long outages, Mimir looks back 30
  minutes for either a successful read or a pending or firing alert for
  the same mount.
- `IdrHostMemoryPressure` and `IdrHostIoPressure` use Linux pressure
  stall information (PSI). They measure the share of time all active
  tasks stall at once, averaged over five minutes. The memory alert fires
  above 10% for 10 minutes and the I/O alert above 20% for 15 minutes.
  A lone backup job on an otherwise idle machine can trigger the I/O alert.
- `IdrHostOomKill` names the machine when the kernel's out-of-memory
  kill counter increases in the last 10 minutes. Check `journalctl -k`
  there to identify the process and see whether a cgroup reached its
  memory limit.
- On machines with ZFS enabled, `IdrZfsPoolUnhealthy` names the machine,
  imported pool and reported state, such as `degraded`.

Leave `exported_collector`, `exported_device`, `exported_fstype`,
`exported_mountpoint`, `exported_state` and `exported_zpool` available
for Alloy when choosing machine or host labels.
To [adjust the rules](../telemetry/README.md#alerts) on all receiving sinks,
apply the same changes to every contributing collector in the monitoring role.

```nix
# In the monitoring role
idr.telemetry.sources.host.alerts = {
  idr-filesystem.rules.IdrFilesystemSpaceLow.for = "30m";
  idr-zfs.rules.IdrZfsPoolUnhealthy.enable = false;
};
```

### Dashboards

The [dashboards](../telemetry/README.md#dashboards) of a source follow its
data too. Each sink's `received` lists, by source, the signals that the routes
take to the sink. `top.idr-lib.alloy.dashboards` gives a Grafana the
dashboards whose inputs reach its data sources, by the sinks whose tenants
those data sources read. [Grafana](../grafana/README.md#dashboards-folders-and-alerting)
shows how. A dashboard reaches Grafana, or changes there, when Grafana's
machine is deployed. A sink of the kind `otlp` takes several signals. Map a
data source to it as `{sinks = ["cloud"]; signal = "logs";}`.
If collectors use the same sink name for different destinations, choose one
with `{sinks = ["logs"]; match = {id = top.self.idr.meta.roles.logs.lokiGatewayId; tenant = "production";};}`.
Match against the sink's ID, which is the ingest gateway's ID when it has one.

### While a sink is down

Disk queues and write-ahead logs belong to their destination. If a sink
moves, Alloy starts a fresh buffer and keeps the old one on disk for rollback
while the sink keeps its name. Removing the sink frees those buffers on the
next start. If an external service uses the same endpoint for different
accounts, set a public
`queueIdentity` for the account and keep it when rotating credentials.
Before upgrading from a version that lacks destination labels, let pending
exports drain if you need to keep them.

| Signal | Kept | Lost |
|---|---|---|
| Logs of the journal, to `loki` | In the journal, as long as journald keeps the entries. After a restart, or a deployment that changes the machine's sources, their units or the routes, the collector reads them up to `buffer` back. | When the collector stops during an outage: what it read and did not send, about 10 MiB per sink. Entries that the backend refuses for good. |
| Metrics, to `mimir` | Up to `buffer`, while the collector runs | What was not sent when the collector restarts or the sink changes. Samples that the backend refuses, such as those over a limit. |
| Traces, logs pushed with OTLP | Up to `queueSize` on disk, also when the collector restarts | The newest, while the queue is full |
| Everything, to `otlp` | Up to `queueSize` on disk for each of logs, metrics and traces, also when the collector restarts | The newest, while a queue is full |
| Profiles | For seconds | The rest |

While the collector restarts, it refuses programs' pushes and skips scrapes.
It stops within a minute and a half while a sink is down. While a `pyroscope`
sink is down, the eBPF profiler waits for the collector's attempts to reach
it. The profiler drops what it did not send within 15 seconds, for the other
sinks too.

### Changing the configuration

The collector's components are in `idr.alloy.components`, by type and label.
They are in Alloy's format, as `top.idr-lib.alloy` writes it, with every value
as a default. A definition under their label adds arguments and blocks that
they do not have, or replaces a value.

A list replaces the generated list whole. This applies to a list of receivers,
which places a component of your own between two of them. It also applies to
`rule` blocks, which in the collector's relabel components set the identity
labels and attribute the journal to sources. Filter in a component of your
own, or in a block that the component lacks, as below.

The labels of the generated components:

- `k_<sink>` for the components of a sink. These exist whenever the sink does.
  The exception is the journal reader of a `loki` or `otlp` sink
  (`loki.source.journal` and `loki.relabel`, and for `otlp` the components
  that turn its entries into OTLP). It exists only while a route takes the
  logs of a source to the sink.
- `destinationLabel` of the sink for `prometheus.remote_write` and
  `otelcol.storage.file`, whose data stays with that destination.
- `k_<sink>__k_<sink>[__k_<sink>…]` for the `pyroscope.write` of a source
  that goes to several Pyroscope sinks. It has endpoints of its own, apart
  from each sink's `k_<sink>`.
- `c_<container>__k_<sink>` for the reader of a container's journal. Its rules
  are in `loki.relabel.containers`.
- `j_<sink>` for the `loki.process` that holds the
  [journal stages](../telemetry/README.md#a-modular-service) of the machine's
  sources. It exists only while a source declares stages. A sink's journal
  readers forward to it alone, and its `stage.match` is generated: put a
  component of your own after it, in its `forward_to`.
- `s_<source>` for the components of a source, and
  `s_<source>__<declaration>` for those of a declaration. These exist only
  while a route takes what the source declares.
- `ebpf__k_<sink>[__k_<sink>…]` for the `pyroscope.relabel` of each set of
  sinks. The eBPF profiler's profiles arrive at `pyroscope.receive_http.ebpf`,
  which hands them to these components.

In labels, every character other than letters, digits and `_` becomes `_`.

The sink `metrics` drops the metrics of Go's garbage collector before Mimir:

```nix
# nix/role/monitoring/nixos-module.nix, in the alloy service, written as {config, ...}: { ... }
idr.alloy = {
  components."prometheus.remote_write".${config.idr.alloy.sinks.metrics.destinationLabel}.endpoint =
    top.idr-lib.alloy.block {
      write_relabel_config = top.idr-lib.alloy.block {
        source_labels = ["__name__"];
        regex = "go_gc_.*";
        action = "drop";
      };
    };
  blocks.logging.level = "warn";
};
```

Components of your own go there too, under labels of your own.

- The blocks of one attribute set are written in the order of their names.
  Where their order matters, as for the stages of `loki.process`, give the
  component as a list of attribute sets, such as
  `[{forward_to = …;} {"stage.regex" = …;} {"stage.labels" = …;}]`.
- A [secret reference or source](../secrets/README.md#secrets-in-module-options)
  can take the place of a value. Alloy reads it again when it changes.
- The build validates the configuration with Alloy's own check.
- Alloy loads components of public preview and of general availability.
  `stabilityLevel = "experimental"` loads experimental ones too, and
  `communityComponents = true` those of its community.

### Deployments and state

A deployment that changes the configuration reloads Alloy. The deployment
fails when Alloy refuses the configuration. A start waits until Alloy
replayed its write-ahead logs and loaded the configuration.

Alloy keeps the journal's positions, the write-ahead logs and the queues in
`/var/lib/private/alloy-<role-id>`, which the default machine keeps over a
reboot. Set `idr.dataDirs.default.path` to keep them elsewhere. A start
removes the state of components that the configuration no longer has, such as
a removed sink's queue.

The eBPF profiler keeps no state. Its configuration, in
`/etc/system-services/alloy-<role-id>/ebpf.alloy`, changes only with its
ports and Alloy's version, and a change restarts the profiler.

Alloy's UI, health and own metrics are on `127.0.0.1:9099` in its namespace:

```sh
nsenter --net=/run/idr-mesh-netns/alloy-<role-id>/namespace curl -s http://127.0.0.1:9099/-/healthy
```
