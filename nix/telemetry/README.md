## Telemetry

Services declare what they emit: logs, metrics, traces and profiles. A
collector, one modular service on the machine, reads these signals and sends
them on. This module connects the two on the machine:

- The collector reaches each declared endpoint, across network namespaces and
  through nothing else.
- Each program reaches its endpoint for OTLP the same way.
- Root copies declared metrics files to where the collector reads them.

Every machine and every modular service has the options, mesh workloads and
other modular services alike. A machine without a collector runs nothing for
them.

### A modular service

Declare the service's endpoints next to it. This example shows a
[role](../../docs/mk-role.md) file. A `# ...` comment marks settings left out.

```nix
# nix/role/orders/nixos-module.nix
top: {config, lib, ...}: let
  roleName = "orders-${(lib.importJSON ./meta.json).id}";
  cfg = config.idr.roles.${roleName};
in {
  # ... generated role declarations

  config = lib.mkIf cfg.enable {
    system.services.orders = {config, ...}: {
      # ... process, mesh ID and peers
      idr.telemetry = {
        labels.team = "shop";
        # Pulled over HTTPS from a port of the service.
        metrics.app = {
          format = "prometheus";
          tcp = {
            port = 9464;
            tls = {
              serverName = "orders.example.test";
              caFile = ./orders-ca.pem;
              client = {inherit (config.idr.certificates.cluster.issue.monitor) cert certKey;};
            };
          };
        };
        # A file that the program keeps up to date.
        metrics.queue = {
          format = "prometheus";
          file = "/run/orders/queue.prom";
        };
        # A log file that the program writes in place of standard output.
        logs.access = {
          format = "text";
          file = "/var/log/orders/access.log";
        };
        # Changes the service's journal entries before any sink gets them.
        journal.stages = [
          {"stage.replace" = {expression = "token=(\\S+)"; replace = "redacted";};}
        ];
        # Pushed by the program with OTLP.
        traces.requests = {};
        # Pushed by the program with a Pyroscope SDK.
        profiles.app.format = "pyroscope";
        # Traced and measured with eBPF, without the program's help.
        beyla = {
          enable = true;
          instrument = [{exe_path = "*/bin/orders";}];
        };
      };
      systemd.service.environment = {
        OTEL_EXPORTER_OTLP_ENDPOINT = "http://${config.idr.telemetry.otlp.http}";
        PYROSCOPE_SERVER_ADDRESS = "http://${config.idr.telemetry.pyroscope.address}";
      };
    };
  };
}
```

The journal of the service's units is collected without a declaration. You
choose the names of the declarations. The name of a pulled endpoint becomes
the `endpoint` label of its metrics.

- **Pushed** (`format = "otlp"`, the default of logs, metrics and traces): the
  program sends to `otlp.grpc` or `otlp.http`. The machine sets these as
  `host:port` once the service declares such a signal. In a private
  namespace, they are `localhost:4317` and
  `localhost:4318`. Set `otlp.grpcPort` and `otlp.httpPort` where the program
  itself listens on these ports.
- **Pushed profiles** (`format = "pyroscope"`): the program sends profiles with
  a Pyroscope SDK, over Pyroscope's ingest or push API, to
  `pyroscope.address`. In a namespace of the service's own, that is
  `localhost:4040`. Set `pyroscope.port` where the program itself listens on
  4040. The SDKs take the address as the server address, with `http://`
  before it.
- **Pulled** (`prometheus` metrics and `pprof` profiles with `tcp`): the
  collector connects to `tcp.port` at `tcp.address`, `127.0.0.1` by default.
  It connects in the network namespace of `tcp.unit`, the service's main unit
  by default. Scrapes of metrics follow `tcp.path` every `tcp.interval`.
  For HTTPS, set `tcp.tls.serverName` to the certificate's DNS name and
  optionally `tcp.tls.caFile` to a public PEM bundle. Otherwise the proxy
  trusts the machine's CAs. For mutual TLS, set `tcp.tls.client` to a
  certificate and key as in the example, which uses a
  [step-ca request](../step-ca/README.md). Otherwise omit `client`.
  Use the same TLS settings for metrics and profiles on one listener.
- **Files** (`prometheus` metrics with `file`): root copies the file for the
  collector and keeps its modification time, which tells how old the metrics
  are.
- **Log files** (`text` logs with `file`): a unit of the machine,
  `idr-telemetry-log-<source>-<name>-<hash>`, writes each line that the file
  gains to the journal as the service's.
- **Journal stages** (`journal.stages`): the collector applies these stages
  of Alloy's [`loki.process`](https://grafana.com/docs/alloy/latest/reference/components/loki/loki.process/)
  to the service's journal entries, in their order. Use them to redact a
  secret that the program logs, to drop noise or to set an entry's time.
  They cover the lines of log files, but not logs pushed with OTLP, and
  they cannot change an entry's labels. Put the stages of a `stage.match`
  in its body, as a list where their order matters. Keep the collector's
  own log level above `debug` where stages redact: at that level Alloy logs
  an entry that a stage did not match as it came. The machine's journal
  keeps the lines as the program wrote them, and the stages apply only to
  the units that the source claims when the collector reads them: an entry
  of a unit that has left the source, as of a log file's former follower,
  is the host's.
- **eBPF** (`beyla`): the collector traces and measures the requests of the
  processes that `instrument` selects, as the source's traces and metrics.
  See [eBPF instrumentation](../alloy/README.md#ebpf-instrumentation).

A sub-service is a source of its own, named after its unit.

A module evaluated without IDR's NixOS modules, as in a check of its own,
imports `top.inputs.idr.modules.service.telemetry`. There `otlp.grpc`,
`otlp.http` and `pyroscope.address` read null, and `collecting` reads false.

### Host services

Group units of the machine that are not a modular service into a source of
their own:

```nix
# nix/role/database/nixos-module.nix
top: {config, lib, ...}: let
  roleName = "database-${(lib.importJSON ./meta.json).id}";
  cfg = config.idr.roles.${roleName};
in {
  # ... generated role declarations

  config = lib.mkIf cfg.enable {
    services.postgresql.enable = true;
    services.prometheus.exporters.postgres = {
      enable = true;
      listenAddress = "127.0.0.1";
    };
    idr.telemetry.sources.postgresql = {
      units = ["postgresql.service" "prometheus-postgres-exporter.service"];
      metrics.server = {
        format = "prometheus";
        tcp = {
          port = 9187;
          unit = "prometheus-postgres-exporter.service";
        };
      };
    };
  };
}
```

- `units` lists full unit names. `<name>@.service` stands for every instance.
- A unit belongs to one source at most.
- A host source cannot take the name of a modular service.
- `tcp.unit` names a unit of the machine. When it is null, the collector
  connects in the root network namespace.
- A source that pushes finds its endpoints in
  `config.idr.telemetry.sources.<name>.otlp` and `.pyroscope.address`.

IDR's modules group their units under the following sources.

- `idr-mesh`, `idr-etcd`, `idr-backup`, `idr-microvm` and `idr-ipsec`.
- `idr-secrets` for secret generation and notifications, `idr-disk-unlock`
  for disk key rotation, `idr-disk-unlock-<port>@` for unlock requests,
  `idr-oidc-tokens` for machine tokens and `idr-niks3-upload` for binary cache
  uploads. A workload's OIDC renewal units belong to the workload.
- The server preset's SSH and network units, as `ssh` and `network`, with
  `idr-networkd` for the traces of its reconciliation.
- `pci` for [PCI device assignment](../pci/README.md).
- Each [NixOS container](../preset/README.md#nixos-containers), as
  `container-<name>`.

`idr.telemetry.helperUnits.<source>` adds the units of other modules that work
for a source, such as the mesh's units for a workload. Their journal is the
source's.

Entries of the journal that no source claims belong to implicit sources,
which take `journal.stages` too, as `idr.telemetry.sources.host.journal.stages`:

- `host`: units of no source.
- `kernel` and `audit`.
- `unattributed`: entries without a unit. Any process can write such entries,
  with an identifier and text of its choice. Send them where `host` goes, and
  base alerts on `audit` or on sources with units.

### Labels

```nix
# nix/machine/<name>/configuration.nix
idr.telemetry.labels.environment = "production";
```

The collector puts the machine's labels and the source's labels on every
signal of a source. A source's own label replaces the machine's label of the
same name. The collector also puts `machine`, the host name, and `source`, the
source's name. A sender cannot change these two. Correlate signals on them.

### Alerts

Declare alerting rules next to what they watch, in groups. A group on a
modular service, with a unit test:

```nix
# nix/role/orders/nixos-module.nix, in the role's config = lib.mkIf cfg.enable { ... }
system.services.orders = {
  # ... as above
  idr.telemetry.alerts.orders = {
    rules.OrdersFailing = {
      expr = ''sum by (machine) (rate(orders_failed_total{source="orders"}[5m])) > 1'';
      for = "10m";
      labels.severity = "page";
      annotations.summary = "Orders fail on {{ $labels.machine }}.";
    };
    tests = [
      {
        interval = "1m";
        input_series = [
          {series = ''orders_failed_total{source="orders", machine="m1"}''; values = "0+120x20";}
        ];
        alert_rule_test = [
          {
            eval_time = "15m";
            alertname = "OrdersFailing";
            exp_alerts = [
              {
                exp_labels = {machine = "m1"; severity = "page";};
                exp_annotations.summary = "Orders fail on m1.";
              }
            ];
          }
        ];
      }
    ];
  };
};
```

And one on a host source, in LogQL:

```nix
# nix/role/database/nixos-module.nix, in the role's config = lib.mkIf cfg.enable { ... }
idr.telemetry.sources.postgresql.alerts.postgresql = {
  language = "logql";
  rules.PostgresqlPanics.expr =
    ''sum by (machine) (count_over_time({source="postgresql"} |= "PANIC" [5m])) > 0'';
};
```

[Alloy](../alloy/README.md#alerts) says to which rulers the collector takes
each group. While the machine collects, its build checks every group with
`promtool` or `lokitool`. The build also runs the `tests`, in the format of
`promtool test rules`. A group that fails them fails the build.

Where a rule is about its source, name the source in the expression. A module
that can run under several names scopes its expressions with its own name,
`source="${config.systemd.unitName}"`.

IDR modules ship alert rules as defaults. Set a rule's `expr` or `for` to
change it, or set `enable = false` to disable it.

```nix
# nix/role/monitoring/nixos-module.nix, in the role's config = lib.mkIf cfg.enable { ... }
idr.telemetry.sources = lib.mkIf config.idr.mesh.enable {
  idr-mesh.alerts.idr-mesh.rules = {
    IdrMeshRolloutBehind.for = "3h";
    IdrMeshNoPublicAddress.enable = false;
  };
};
```

The ruler takes a group of a source once from all the machines that declare
it. If two of them declare the group differently, the ruler's machine fails
to build. Change the group in the role or in a shared module, so that every
machine that declares it gets the same change.

### Dashboards

Declare Grafana dashboards next to what they show. Their inputs are the data
sources that they query, by signal:

```nix
# nix/role/orders/nixos-module.nix, in the role's config = lib.mkIf cfg.enable { ... }
system.services.orders = {
  # ... as above
  idr.telemetry.dashboards.overview = {
    file = ./dashboards/orders.json;
    folder = "Shop";
    inputs = {
      metrics.signal = "metrics";
      logs = {signal = "logs"; optional = true;};
    };
  };
};
```

- The file is Grafana's classic JSON model, or a resource of
  `dashboard.grafana.app/v2beta1` or `v2`.
- It refers to the data sources of an input by the input's variable, as
  `${metrics}`, and to no other data source. The machine's build checks that.
  Grafana's build checks the rest.
- A Grafana whose role takes the collectors' dashboards, as in
  [Grafana](../grafana/README.md#dashboards-folders-and-alerting), gets the
  dashboard as `<source>-<name>`. It gets it when one of its data sources
  reads a tenant that receives an input's signal from the source.
- An input offers every such data source of that Grafana. An `optional` input
  can offer none, and its panels then show nothing.
- `inputs.<name>.source` names another source of the machine, such as a
  sub-service.
- A module that runs under several names sets `sourceVariable = "source"` and
  queries `{source="$source"}`.
- Machines that declare a source's dashboard declare it alike, as for alert
  groups.

IDR's modules ship dashboards. `enable = false` leaves one out:

```nix
# nix/role/monitoring/nixos-module.nix, in the role's config = lib.mkIf cfg.enable { ... }
idr.telemetry.sources = lib.mkIf config.idr.mesh.enable {
  idr-mesh.dashboards.workloads.enable = false;
};
```

### What the collector reaches

On a machine with pull endpoints, one internal Envoy runs as
`idr-telemetry-scrape.service` in the collector's network namespace.
It reloads the declared listeners and routes on deployment. A private Unix
socket for each listener leads to a systemd proxy in the source's namespace.
Only the gateway's group and root can open those sockets. Pushes use
systemd's TCP proxies in the opposite direction.

The gateway and the units named `idr-telemetry-<pull|push>-<source>-<port>-<hash>`
log to the collector's source. Inspect them with

```sh
systemctl list-units 'idr-telemetry-*'
```

- Across namespaces the pull proxy accepts only GET requests for the exact
  declared metrics paths and Alloy's pprof requests on that listener.
  It supplies its own Host header, discards caller headers and removes
  redirect locations. A pprof declaration allows `allocs`, `block`, `goroutine`,
  `mutex` and `profile?seconds=14` under `/debug/pprof/`.
- Programs in the collector's own namespace can connect to each other
  directly. Keep services that need this isolation in separate namespaces.
- In root, `physical` or a [shared namespace](../network/README.md#place-a-service),
  any process can push as any source in that namespace. Each source sends
  to an address of its own, on ports 1017 and 1018 for OTLP and 1019 for
  profiles, which only root binds. Any process there can also send profiles
  of any size, which the collector holds in memory.
- Processes of one source that push the same metrics with OTLP set distinct
  `service.instance.id` resource attributes.
- A program whose pushed signal reaches no collector, as on a machine without
  one, sees its exports fail. A module that pushes declares the push behind an
  option of its own.

### Collectors

The module of a collector sets `idr.telemetry.collector.enable` on its
service. A machine has one collector at most, and none in containers. The
collector runs in a network namespace of its own, as a mesh workload does. It
reads each source of the machine in `idr.telemetry.collector.inventory`:

- The source's labels, units, alert groups and dashboards.
- Its OTLP addresses and the address of its pushed profiles.
- Its pull addresses, profile addresses and metrics directory.

The collector's unit reads the metrics directories as a member of the group
`idr-telemetry`, which exists while the machine collects.

A module that writes telemetry only for a collector reads
`idr.telemetry.collecting`, of the machine or of its service. What a service
runs and declares can depend on it. Whether a modular service or a sub-service
exists cannot depend on it, because the machine finds the collector among them.

Modules that run units in a network namespace declare the namespace in
`idr.telemetry.namespaces`, and each unit's namespace in
`idr.telemetry.unitNamespaces`. The mesh does this for its workloads, and the
preset for `physical`.
