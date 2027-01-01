## Alertmanager

Run [Prometheus Alertmanager](https://prometheus.io/docs/alerting/latest/alertmanager/)
on the [IDR service mesh](../mesh/README.md) or in a private network
namespace. It takes the alerts of the rulers of [Mimir](../mimir/README.md) and
[Loki](../loki/README.md) and groups them. It sends notifications, for
example to a chat's webhook or by e-mail. [Grafana](../grafana/README.md)
shows its alerts and silences.

Import `modules.service.alertmanager` into a modular service. Write
Alertmanager's own configuration, as described in the
[configuration reference of the default package (0.35.1)](https://github.com/prometheus/alertmanager/blob/v0.35.1/docs/configuration.md),
under `idr.alertmanager.settings`. Alertmanager listens on port 9093 of its
network namespace. No mesh peer reaches it unless its entry lists the port in
`inbound`.

### Three replicas

Enable the `alerting` role on three machines in the same mesh. It sends
alerts with `severity="page"` to a pager and sends other alerts to a chat's
webhook. Each machine has its own `p1/alertmanager-<role-id>` dataset. Mimir
on `metrics-1`, Loki on `logs-1` and Grafana on `grafana-1` reach the replicas
through their modules. The role declares the mesh IDs of Alertmanager and of
its query gateway for Grafana in its [metadata](../../docs/mk-role.md#role-metadata).

```nix
# nix/role/alerting/flake-module.nix
idr.meta.roles.alerting.alertmanagerId = "a1e100000001";
idr.meta.roles.alerting.alertmanagerQueryGatewayId = "a1e100000002";
```

```nix
# nix/role/alerting/nixos-module.nix
top: {config, lib, ...}: let
  meta = top.self.idr.meta.roles.alerting;
  cfg = config.idr.roles.${meta.name};
  inherit (top.self.idr.meta) roles;
  services = machine: top.self.nixosConfigurations.${machine}.config.system.services;
in {
  key = toString ./nixos-module.nix;
  options.idr.roles.${meta.name}.enable = lib.mkEnableOption "the alerting role";

  config = lib.mkIf cfg.enable {
    system.services."alertmanager-${meta.id}" = {
      imports = [
        top.inputs.idr.modules.service.alertmanager
        top.inputs.idr.modules.service.envoy-gateways
        (services "metrics-1")."mimir-${roles.metrics.id}".idr.mimir.alertmanager.module
        (services "logs-1")."loki-${roles.logs.id}".idr.loki.alertmanager.module
        (services "grafana-1")."grafana-${roles.grafana.id}".idr.grafana.datasources.alerts.module
      ];
      idr.mesh.id = meta.alertmanagerId;
      idr.dataDirs.default = {
        path = "/p1/alertmanager-${meta.id}";
        requiredMount = true;
      };
      idr.envoy.gateways.outbound = {
        id = roles.egress.egressId;
        psk = {sopsFile = ./egress-psk.enc.json; key = "egress"; generate.wireguard.psk = true;};
        egress.hosts = ["chat.example.com:443" "pager.example.com:443"];
      };
      idr.alertmanager = {
        replicas = {
          enable = true;
          minimumMembers = 3;
          psk = {sopsFile = ./alerting-psk.enc.json; key = "replicas"; generate.wireguard.psk = true;};
        };
        settings = {
          route = {
            receiver = "chat";
            group_by = ["alertname" "source"];
            routes = [{matchers = [''severity="page"'']; receiver = "pager";}];
          };
          receivers = [
            {
              name = "chat";
              webhook_configs = [{url_file = {sopsFile = ./alerting.enc.json; key = "chat_webhook";};}];
            }
            {
              name = "pager";
              webhook_configs = [{
                url = "https://pager.example.com/api/alerts";
                http_config.authorization.credentials_file = {sopsFile = ./alerting.enc.json; key = "pager_token";};
              }];
            }
          ];
        };
      };
    };

    disko.devices.zpool.p1.datasets."alertmanager-${meta.id}".type = "zfs_fs";
  };
}
```

Use the hostname in the chat webhook URL for the first entry in `egress.hosts`.
Import the service's `idr.envoy.gateways.outbound.module` on the
[Envoy egress](../envoy/README.md#gateways) and give the gateway a
[route](../network/README.md#route-traffic) to both hosts on TCP port 443 and a
[DNS upstream](../network/README.md#resolve-names).

The rulers connect directly to Alertmanager. Grafana connects through a
query gateway with its own mesh ID.

```nix
# nix/role/metrics/nixos-module.nix, in the mimir service
idr.mimir.alertmanager = {
  id = top.self.idr.meta.roles.alerting.alertmanagerId;
  psk = {sopsFile = ./alerting-psk.enc.json; key = "mimir"; generate.wireguard.psk = true;};
};

# nix/role/logs/nixos-module.nix, in the loki service
idr.loki.alertmanager = {
  id = top.self.idr.meta.roles.alerting.alertmanagerId;
  psk = {sopsFile = ./alerting-psk.enc.json; key = "loki"; generate.wireguard.psk = true;};
};

# nix/role/grafana/nixos-module.nix, in the grafana service
idr.grafana.datasources.alerts = {
  kind = "alertmanager";
  id = top.self.idr.meta.roles.alerting.alertmanagerId;
  queryGateway = top.self.idr.meta.roles.alerting.alertmanagerQueryGatewayId;
  psk = {sopsFile = ./alerting-psk.enc.json; key = "grafana"; generate.wireguard.psk = true;};
  password = {sopsFile = ./alerting-psk.enc.json; key = "password"; generate.password.length = 64;};
};
```

The [Grafana data source](../grafana/README.md#data-sources) can read alerts
and manage silences through the gateway. Only direct API peers can submit
alerts. Replicas use TCP and UDP 9094 for gossip. Alertmanager has no tenant
isolation. Run one cluster per trust domain.

The rulers send each alert to every replica. Gossip shares silences and the
notification log, so a healthy cluster sends each notification once. More
than one replica can notify while membership converges or during a network
partition, as upstream's
[Alertmanager high availability](https://prometheus.io/docs/alerting/latest/high_availability/)
describes.

Each replica keeps snapshots of its silences and notification log in
`/p1/alertmanager-<role-id>/data`, which IDR mounts as its state directory. If
all replicas crash, changes since their last snapshots can be lost. Without
`idr.dataDirs.default.path`, the default machine loses this state at every boot, as
[Service data directories](../systemd/README.md#data-directories-of-modular-services)
explains.

### Send warnings to ntfy

Add a private `alerts` topic to the [ntfy role](../ntfy/README.md#two-candidates-one-active-server).
Give Alertmanager its own publishing token. Alice can
[subscribe](../ntfy/README.md#publish-and-subscribe) with her existing login.

```nix
# In the notify service
idr.ntfy = {
  users.alice.access.alerts = "read-only";
  users.alertmanager = {
    access.alerts = "write-only";
    tokens.publish = {
      sopsFile = ./alerts.enc.json;
      key = "token";
      generate.password.length = 29;
    };
  };
  clients.alerts = {
    meshId = top.self.idr.meta.roles.alerting.alertmanagerId;
    psk = {sopsFile = ./alerts.enc.json; key = "psk"; generate.wireguard.psk = true;};
    user = "alertmanager";
    token = "publish";
  };
};
```

Add a route to the [alerting role](#three-replicas), as an entry in the
`imports` of its `alertmanager` service. Keep `alertname` in `group_by` for
the notification title. Pages still go to the pager and alerts matching
neither route go to the chat.

```nix
({config, lib, ...}: let
  notify = (services "notify1")."notify-${roles.notify.id}";
  client = config.idr.ntfy-client.alerts;
in {
  imports = [notify.idr.ntfy.clients.alerts.module];
  idr.ntfy-client.alerts.onChange = "none";
  idr.alertmanager.settings = {
    route.routes = lib.mkAfter [{
      matchers = [''severity="warning"''];
      receiver = "ntfy";
    }];
    receivers = [{
      name = "ntfy";
      webhook_configs = [(client.alertmanagerWebhook "alerts")];
    }];
  };
})
```

`alertmanagerWebhook` takes a topic name and returns a native webhook
configuration. Subscribers receive the group's status, alert name and
count, with up to 960 characters of machine names and summaries. To omit
resolution notifications, use
`[((client.alertmanagerWebhook "alerts") // {send_resolved = false;})]`
for `webhook_configs`.

Alertmanager reads the token file on each request. Follow
[ntfy's rotation procedure](../ntfy/README.md#operation) and deploy all
replicas within 48 hours of promotion.

### Send email through KumoMTA

Give the [alerting role](#three-replicas) one sender address on the
[mail gateway](../kumomta/README.md#a-gateway-and-its-clients). All
Alertmanager replicas share the same mesh ID.

```nix
# In idr.kumomta of the mail service, alongside clients.billing
clients.alerts = {
  meshId = top.self.idr.meta.roles.alerting.alertmanagerId;
  psk = {sopsFile = ./alerts-psk.enc.json; key = "psk"; generate.wireguard.psk = true;};
  senders = ["alerts@example.com"];
};
```

Add the following entry to the `imports` of the `alertmanager` service in the
[three-replica example](#three-replicas). The pager route still matches
first. Other alerts with `team="ops"` send email when they fire and when
they resolve. Unmatched alerts still go to the chat.

```nix
({config, lib, ...}: let
  grant = (services "mail-1")."mail-${roles.mail.id}".idr.kumomta.clients.alerts;
  smtp = config.idr.kumomta-client.alerts;
in {
  imports = [grant.module];
  idr.alertmanager.settings = {
    route.routes = lib.mkAfter [{
      matchers = [''team="ops"''];
      receiver = "ops-mail";
    }];
    receivers = [{
      name = "ops-mail";
      email_configs = [{
        smarthost = "${smtp.host}:${toString smtp.port}";
        from = lib.head grant.senders;
        to = "ops@example.com";
        require_tls = false;
        send_resolved = true;
      }];
    }];
  };
})
```

The [gateway's mesh listener](../kumomta/README.md#applications) offers
no STARTTLS. The mesh encrypts this hop and identifies the sender, so
Alertmanager needs no SMTP password. KumoMTA handles onward delivery.

### Single instance

For a single instance on the mesh, enable the role on one machine and omit
`idr.alertmanager.replicas`.

Outside the mesh, omit `idr.mesh.id` and join a [private network
namespace](../network/README.md) with the local webhook receiver and the
rulers. They can reach Alertmanager at `http://127.0.0.1:9093`. Share the
namespace only with services trusted to manage alerts and silences.

```nix
# In the alerting role, in place of the alertmanager service above
idr.network.namespaces."alerting-${meta.id}" = {};
system.services."alertmanager-${meta.id}" = {
  imports = [top.inputs.idr.modules.service.alertmanager];
  idr.network.join = "alerting-${meta.id}";
  idr.dataDirs.default = {path = "/p1/alertmanager-${meta.id}"; requiredMount = true;};
  idr.alertmanager.settings = {
    route.receiver = "local";
    receivers = [{
      name = "local";
      webhook_configs = [{url = "http://127.0.0.1:9080/";}];
    }];
  };
};
```

### Settings

idr sets no defaults in the settings. A secret, as a SOPS source or a
[secret reference](../secrets/README.md#secrets-in-module-options), takes
the place of a file's path, as in `url_file` and `credentials_file` of the
example.

idr serves the API at the root of the port. Give Alertmanager's other flags
in `process.flags`. For example, `--web.external-url` sets the address of the
links in its notifications, `http://<host name>:9093` by default. The next
section explains `--dispatch.start-delay`.

```nix
# nix/role/alerting/nixos-module.nix, in the alertmanager service
process.flags = {
  "--web.external-url" = "https://alerts.example.com/";
  "--dispatch.start-delay" = "4m";
};
```

### Deployments

A deployment that changes only the settings or a secret named in them
reloads Alertmanager and keeps the alerts it holds. If Alertmanager refuses
the new configuration, it keeps serving the previous one and the deployment
fails. A change of which secrets the settings hold, of the package or of the
flags restarts Alertmanager. The mesh restarts the replicas one at a time.
The rulers find a restarted replica again and send it the firing alerts.

A restarted replica can notify before it receives the alert that inhibits
the notification. With inhibition rules, set `--dispatch.start-delay` long
enough for mesh readiness, the rulers' DNS refresh and their next resend. The
example uses four minutes, with the default one minute for each of DNS
refresh, resend delay and rule evaluation.

### Monitoring

Alertmanager logs to the journal. Its metrics, at `/metrics` on its port,
are declared as the [telemetry](../telemetry/README.md) endpoint
`alertmanager`. The telemetry proxy allows only that scrape.
The `idr-alertmanager` rules report failed notifications by integration.
Set `replicas.minimumMembers` to alert when a replica sees fewer gossip
members for ten minutes, counting itself.
The mesh uses `/-/ready` to publish ready replicas in DNS. During
a rolling restart, a draining replica continues to serve clients that already
have its address, as
[Health checks and rolling restarts](../mesh/README.md#health-checks-and-rolling-restarts)
explains.
