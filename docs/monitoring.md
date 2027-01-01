## Monitoring

IDR collects the journal, metrics, traces and profiles of every machine. One
collector runs on each machine. The backends that keep the data run as
[mesh](../nix/mesh/README.md) workloads:

| Part | Module | Guide |
|---|---|---|
| What a service emits | `idr.telemetry` | [Telemetry](../nix/telemetry/README.md) |
| Collecting and routing | `modules.service.alloy` | [Alloy](../nix/alloy/README.md) |
| Logs | `modules.service.loki` | [Loki](../nix/loki/README.md) |
| Metrics and alert rules | `modules.service.mimir` | [Mimir](../nix/mimir/README.md) |
| Traces | `modules.service.tempo` | [Tempo](../nix/tempo/README.md) |
| Profiles | `modules.service.pyroscope` | [Pyroscope](../nix/pyroscope/README.md) |
| Dashboards | `modules.service.grafana` | [Grafana](../nix/grafana/README.md) |
| Notifications | `modules.service.alertmanager` | [Alertmanager](../nix/alertmanager/README.md) |

### How the parts fit

- A service declares the metrics, traces, profiles and logs that it serves or
  sends with `idr.telemetry`. Its journal needs no declaration. IDR's own
  modules declare what theirs emit. The collector can also trace and measure
  a service's requests with eBPF, which the service turns on.
- One role runs the collector on every machine. Its sinks name the backends.
  Its routes choose which sources' signals go to which sink. Collection on the
  machine stays off the mesh. Only the collector's sends cross the mesh, and
  the collector holds them back while a backend is away.
- A backend imports the sink modules of all machines that run the collector.
  These modules open the backend's gateway to the collectors and bring the
  machines' alert rules.
- Grafana's data sources and the rulers' Alertmanager work the same way. The
  side that connects declares, and the other side imports its module.
- Alert groups declared next to a service reach the ruler of the tenant that
  receives the data they query. The machine's build checks them.
- Dashboards declared next to a service reach each Grafana. Their data
  sources are those that read the tenants receiving the service's signals.

### A fleet

- A `monitoring` role, enabled on every machine, runs the collector with its
  sinks and routes, as in
  [Alloy](../nix/alloy/README.md#a-collector-on-every-machine).
- Roles for the backends import the sink modules with
  `top.idr-lib.alloy.sinkModules`. They also import Grafana's data source
  modules and, for the rulers, the Alertmanager's module.
- A role for Grafana declares the data sources, takes the services'
  dashboards with `top.idr-lib.alloy.dashboards`, and declares the sign-in
  behind an [Envoy ingress](../nix/envoy/README.md).

The preferred setup runs each backend, Grafana and the Alertmanager as three
replicas on three machines:

- Loki, Mimir, Tempo and Pyroscope keep their data in object storage, such as
  a [Ceph RADOS gateway](../nix/ceph/README.md#rados-gateways).
- To reduce repeated reads from object storage, give
  [Loki](../nix/loki/README.md#share-cached-chunks-and-query-results),
  [Mimir](../nix/mimir/README.md#cache-repeated-queries) and
  [Tempo](../nix/tempo/README.md#cache-block-lookups) separate
  [Memcached](../nix/memcached/README.md) services.
- Grafana's replicas share a database.
- Tempo's replicas take spans through [Kafka](../nix/kafka/README.md).

Each guide starts with this setup. A single instance on local storage suits a
trial.

Each connection between two services has a PSK of its own. Give it once, as a
[generated WireGuard PSK](../nix/secrets/README.md#generate-a-sops-value)
whose source both machines read. This applies to collector and gateway,
Grafana and query gateway, and ruler and Alertmanager. The build of a backend's
machine evaluates every machine that runs the collector.

### Access to the backends

The backends have no authentication of their own. Each backend takes the
collectors through its gateway, set with `gateway.id`. The gateway is a
sub-service on the machine of each instance:

- It takes only the collectors' pushes.
- It accepts the tenant assigned to the port that the collector reaches.
- So a collector can write only to its sinks' tenants and can query nothing.

For team access, use the [Grafana example](../nix/grafana/README.md#data-sources)
with OIDC and a query gateway for each store. The query gateway is a second
sub-service. It accepts only read requests and restricts each port to the
tenant of the data sources using it. OIDC controls who signs in to Grafana.
Give a team access only to data sources for the tenants it may read.

### When data does not arrive

1. A signal that a source declares and that reaches no sink fails the
   machine's evaluation. A journal that the routes leave out does not fail it.
   Check the routes for the source's name or labels.
2. On the machine, check that the sockets and proxies of the local leg are
   active and that the copier of metric files runs:

   ```sh
   systemctl list-units 'idr-telemetry-*'
   ```

3. Check that the collector is healthy. The collector and its eBPF units
   log why a send fails:

   ```sh
   nsenter --net=/run/idr-mesh-netns/alloy-<role-id>/namespace curl -s http://127.0.0.1:9099/-/healthy
   journalctl -u alloy-<role-id>.service -u alloy-<role-id>-ebpf.service -u alloy-<role-id>-beyla.service
   ```

4. Check that `idr-mesh status` shows the collector registered, with the
   backends' gateways among its peers. See
   [Mesh operations](mesh-operations.md).

[While a sink is down](../nix/alloy/README.md#while-a-sink-is-down) explains
what an outage of a backend costs.
