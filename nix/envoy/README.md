## Envoy

Run [Envoy](https://www.envoyproxy.io) locally or as a gateway on the
[IDR service mesh](../mesh/README.md).

Import `modules.service.envoy` into a modular service and write its
configuration in Envoy's own formats:

- `idr.envoy.resources` holds `listeners`, `clusters`, `routes` (route tables)
  and `secrets`. When you deploy changes to these resources, Envoy applies
  them without restarting.
- Set Envoy's
  [bootstrap fields](https://www.envoyproxy.io/docs/envoy/latest/api-v3/config/bootstrap/v3/bootstrap.proto),
  such as `overload_manager`, directly under `idr.envoy`.

### Local Envoy

Use the [network module](../network/README.md#place-a-service) to place
Envoy with an application. Here both services share the loopback interface
of `jobs-<role-id>`. The application can reach Envoy on port 8081.

```nix
# nix/role/jobs/nixos-module.nix, in config = lib.mkIf cfg.enable { ... }
idr.network.namespaces."jobs-${meta.id}" = {};
system.services = {
  "worker-${meta.id}" = {
    # ... process
    idr.network.join = "jobs-${meta.id}";
  };
  "proxy-${meta.id}" = {
    imports = [top.inputs.idr.modules.service.envoy];
    idr.network.join = "jobs-${meta.id}";
    idr.envoy.httpRedirect = {
      enable = true;
      port = 8081;
    };
  };
};
```

To join a mesh workload, set the proxy's `idr.network.join` to that
workload's unit name without `.service`. They share network access and
DNS and keep their own credentials. Use each service's
[generated telemetry endpoints](../telemetry/README.md#what-the-collector-reaches)
in a shared namespace. Set `idr.mesh.id` on Envoy when it needs its own
mesh identity, for example to use `meshClusters`.

### Gateways

An ingress receives requests for applications. An egress forwards applications'
requests to other domains. Each gateway is an Envoy service with its own
`idr.mesh.id`.

Import `modules.service.envoy-gateways` in the workload and declare its
connections under `idr.envoy.gateways.<name>`. The name is local to the
workload. Its service module can define a gateway's routes and its deployment
role can supply the gateway's mesh ID and PSK. An Envoy service can also act
as a client of other gateways.

Each entry takes one `id`, one `psk`, and an `ingress` block, an `egress`
block, or both. Each direction defaults to `null`. Setting `ingress = {};`
enables ingress with its defaults. Declare each gateway mesh ID once.

For example, this worker receives requests through a public gateway. It
sends webhook deliveries and partner API calls through two different
proxies. Both proxies use port 3128 and have distinct mesh addresses.
The worker module declares the names and the traffic each gateway serves.

```nix
# In the worker service module, alongside its process declaration
top: {config, ...}: {
  imports = [top.inputs.idr.modules.service.envoy-gateways];
  idr.envoy.gateways = {
    public = {
      ingress.envoy = {
        meshClusters.worker = {peer = config.idr.mesh.id; port = 8080;};
        resources.routes = [{
          name = config.idr.envoy.gateways.public.ingress.routes;
          virtual_hosts = [{
            name = "worker";
            domains = ["worker.example.com"];
            routes = [{match.prefix = "/"; route.cluster = "worker";}];
          }];
        }];
      };
      egress = {
        listeners = [];
        forwardProxy.allowPublic = true;
      };
    };
    partner = {
      egress = {
        listeners = [];
        forwardProxy.hostnames = ["api.partner.example.com"];
      };
    };
  };
  idr.mesh.peers.${config.idr.envoy.gateways.public.id}.inbound.http = {proto = "tcp"; port = 8080;};
  systemd.service.environment = {
    HTTPS_PROXY = config.idr.envoy.gateways.public.egress.forwardProxy.url;
    PARTNER_PROXY_URL = config.idr.envoy.gateways.partner.egress.forwardProxy.url;
  };
}
```

The `worker` role imports the worker module and binds the two names to
mesh peers. The worker continues to run its own application process. The
roles declare their services' mesh IDs in their
[metadata](../../docs/mk-role.md#role-metadata).

```nix
# nix/role/worker/flake-module.nix
idr.meta.roles.worker.workerId = "aaaaaaaaaaaa";

# nix/role/ingress/flake-module.nix
idr.meta.roles.ingress.ingressId = "b2b2b2b2b2b2";

# nix/role/egress/flake-module.nix
idr.meta.roles.egress.egressId = "c3c3c3c3c3c3";
```

```nix
# nix/role/worker/nixos-module.nix, in config = lib.mkIf cfg.enable { ... }
system.services."worker-${meta.id}" = {
  imports = [top.self.modules.service.worker];
  idr.mesh.id = meta.workerId;
  idr.envoy.gateways = {
    public = {
      id = top.self.idr.meta.roles.ingress.ingressId;
      psk = {sopsFile = ./public-psk.enc.json; key = "psk"; generate.wireguard.psk = true;};
    };
    partner = {
      id = top.self.idr.meta.roles.egress.egressId;
      psk = {sopsFile = ./partner-psk.enc.json; key = "psk"; generate.wireguard.psk = true;};
    };
  };
};
```

The public gateway imports the worker's `idr.envoy.gateways.public.module`
once for both directions. Its HTTPS listener serves `worker.example.com`
using its configured certificate and the `https` route table.
The partner gateway imports the worker's `idr.envoy.gateways.partner.module`.
Both enable `idr.forwardProxy` and supply `idr.envoy.caSecret` for their
decrypting grants. Each gateway receives only the routes, certificates,
secrets and grants in its entry. For static egress, list each destination in
the serving gateway's `egress.domains`. The workload trusts each CA requested
by an entry's TLS settings.

Each ingress and egress block can set its own inspection policy.
[Coraza HTTP inspection](../coraza/README.md)

#### Gateway options

The following options are relative to `idr.envoy.gateways.<name>`.

| Option | Purpose |
|---|---|
| `id`, `psk` | The gateway's mesh ID and the source of the pre-shared key that it shares with the workload. |
| `ingress.certificates` | Certificates the ingress presents for the application's domains. Pass the `certificate` attributes of [generated secrets](../idr/certs/README.md) or map certificate names to their JSON SOPS files. |
| `ingress.tlsListeners` | Listeners that present those certificates. Defaults to `["https" "http3"]`. |
| `ingress.routes` | Route table for the application. Defaults to `"https"`. Use this name when adding virtual hosts in `ingress.envoy`. |
| `ingress.chain` | A filter chain of the application's own on the TCP listeners of `ingress.tlsListeners`, for connection settings such as HTTP/2 windows. It copies the chain that its `serverNames` select, with `connectionManager` merged in. |
| `egress.domains` | Domains that the application resolves to this gateway. |
| `egress.hosts` | Hosts outside the mesh, as `host:port`, that the application reaches by name through the egress. The egress forwards each connection as it is, TLS included, so the application verifies the host. |
| `egress.tls` | Domains from `egress.domains` reached over HTTPS. The gateway issues `tls:<domain>` for each, and the application trusts its CA. |
| `egress.listeners` | Listeners the application uses. Defaults to `["http"]`, or `["http" "https"]` when `egress.tls` is nonempty, and to `[]` for `egress.hosts` alone. Set to `[]` for forward proxy access alone. |
| `egress.forwardProxy`, `egress.forwardProxies.<grant>` | Destination policy and listener port for a forward proxy grant. The application's HTTP client uses the grant's `url`. |
| `ingress.secrets`, `egress.secrets` | Secret sources the gateway reads and exposes as named generic Envoy secrets. |
| `ingress.envoy`, `egress.envoy` | Native Envoy configuration contributed to the corresponding direction, including listeners, virtual hosts, and clusters. |
| `module` | The gateway imports this module from the workload to configure the mesh peer and serve the selected directions. |

The application can use plain HTTP to reach the egress even when the egress
uses HTTPS to reach the upstream host. In the egress role, give Envoy
[routes](../network/README.md#route-traffic) to each upstream port, including
those in `egress.hosts`, and a [DNS upstream](../network/README.md#resolve-names)
for hosts that it reaches by name. Keep the listeners private. The egress opens the listener ports listed in the
workload's `egress.listeners` for that gateway. A listener also carries
other TCP protocols with a chain of Envoy's `tcp_proxy`. `egress.hosts` makes such
chains, and their listeners, for hosts that the application names.

Applications sharing a listener can each declare several chains, matched by
`filter_chain_match`. A chain the workload defines in its gateway entry's
`egress.envoy` without `filter_chain_match.direct_source_prefix_ranges`
takes the application's own connections. A chain that several applications
define takes the connections of each that defines it without sources, and of
the sources that any of them names. The egress's own chains must name their
sources. IDR picks a chain by the connection's source first, so each
application's chains compete only with its own. Leave the listener's
`filter_chain_matcher` unset.

To terminate HTTPS at the egress, list the domains in the gateway entry's
`egress.tls` and reference `tls:<domain>` in the HTTPS filter chain.
The egress role supplies `idr.envoy.caSecret`, and IDR adds the egress CA to
the application's trust store. See the
[status page health checks](#example-health-checks-through-an-egress)
for both sides of the configuration.

In role files created by [`idr-mk-role`](../../docs/mk-role.md), the generated
`flake-module.nix` passes the flake-parts arguments as `top` to
`nixos-module.nix`. Put the service configuration inside the role's
`config = lib.mkIf cfg.enable { ... };` block. A `# ...` comment marks
settings omitted from an excerpt.

#### Forward proxy for runtime destinations

The project's `webhook-worker` service on `worker-1` sends webhooks to URLs
that customers register at runtime. Give the worker no direct uplink routes.
Both grants use the same gateway ID and PSK.

For each grant, choose `allowPublic` for any public destination or `hostnames`
for exact, case-insensitive DNS names. Each grant for the same workload on the same gateway needs a
different listener port. The default is 3128. A grant with `passwords` also
asks for one of them in `Proxy-Authorization`, under the user name that the
option names.

```nix
# nix/role/webhook-worker/flake-module.nix
idr.meta.roles.webhook-worker.webhookWorkerId = "bbbbbbbbbbbb";

# nix/role/webhook-egress/flake-module.nix
idr.meta.roles.webhook-egress.webhookEgressId = "cccccccccccc";
```

```nix
# nix/role/webhook-worker/nixos-module.nix
top: {config, lib, ...}: let
  meta = top.self.idr.meta.roles.webhook-worker;
  cfg = config.idr.roles.${meta.name};
in {
  key = toString ./nixos-module.nix;
  options.idr.roles.${meta.name}.enable = lib.mkEnableOption "the webhook worker role";

  config = lib.mkIf cfg.enable {
    system.services."webhook-worker-${meta.id}" = {config, ...}: {
      imports = [
        top.self.modules.service.webhook-worker
        top.inputs.idr.modules.service.envoy-gateways
      ];
      idr.mesh.id = meta.webhookWorkerId;
      idr.envoy.gateways.outbound = {
        id = top.self.idr.meta.roles.webhook-egress.webhookEgressId;
        psk = {sopsFile = ./webhook-egress-psk.enc.json; key = "psk"; generate.wireguard.psk = true;};
        egress.listeners = [];
        egress.forwardProxies = {
          public.allowPublic = true;
          partner = {
            port = 3129;
            hostnames = ["api.partner.example.com"];
            envoy.cluster.connect_timeout = "3s";
          };
        };
      };
      systemd.service.environment = {
        HTTPS_PROXY = config.idr.envoy.gateways.outbound.egress.forwardProxies.public.url;
        PARTNER_PROXY_URL = config.idr.envoy.gateways.outbound.egress.forwardProxies.partner.url;
      };
    };
  };
}
```

The worker uses `HTTPS_PROXY` for webhooks and passes `PARTNER_PROXY_URL`
explicitly to its HTTP client for partner requests. Each URL has the form
`http://<gateway-id>.mesh:<port>`.

Enable the forward proxy on the gateway and import the worker's
`idr.envoy.gateways.outbound.module` once to serve both grants. Keep the proxy ports mesh-only.
The same Envoy service can publish separate ingress listeners and serve
static egress listeners. List only the static egress listeners in a client's
`idr.envoy.gateways.outbound.egress.listeners`. Clients can share a proxy port, and Envoy selects
each client's policy by its mesh source address.

```nix
# nix/role/webhook-egress/nixos-module.nix
top: {config, lib, ...}: let
  meta = top.self.idr.meta.roles.webhook-egress;
  cfg = config.idr.roles.${meta.name};
  worker = top.self.nixosConfigurations.worker-1.config.system.services."webhook-worker-${top.self.idr.meta.roles.webhook-worker.id}";
in {
  key = toString ./nixos-module.nix;
  options.idr.roles.${meta.name}.enable = lib.mkEnableOption "the webhook egress role";

  config = lib.mkIf cfg.enable {
    system.services."webhook-egress-${meta.id}" = {config, ...}: {
      imports = [
        top.inputs.idr.modules.service.envoy
        worker.idr.envoy.gateways.outbound.module
      ];
      idr.mesh.id = meta.webhookEgressId;
      idr.forwardProxy.enable = true;
      idr.secrets.egress-ca = {sopsFile = ./egress-ca.enc.json; key = "passphrase"; generate.password = {};};
      idr.envoy.caSecret = config.idr.secrets.egress-ca;
    };
  };
}
```

Enable each role on its machine by the name in its metadata.
`idr.forwardProxy` sets up the routes for the grants' ports and resolves names
with the uplinks' DNS servers. For others, set `idr.network.dns.nameservers` on
the gateway's service. [Resolve names](../network/README.md#resolve-names)

Envoy filters IPv4 and IPv6 addresses before admitting them to the
forward-proxy DNS cache. The filter covers IP literals and refreshed DNS
answers. It blocks mesh, private, loopback, link-local, and reserved
addresses, including known metadata endpoints. The filter applies to the
forward proxy's upstream clusters. The proxy also does not reach its own
machine or the ports that the machine publishes.

Set `idr.forwardProxy.blockedDestinations` for protected IPs or networks
that use public addresses. Include public addresses that destination NAT
redirects to protected networks. Envoy checks the destination before the
host routes or translates it. If a DNS refresh returns only blocked
addresses, Envoy can retain the previous allowed address. [Envoy DNS cache settings](https://www.envoyproxy.io/docs/envoy/v1.40.2/api-v3/extensions/common/dynamic_forward_proxy/v3/dns_cache.proto#extensions-common-dynamic-forward-proxy-v3-dnscacheconfig)

- For HTTPS, the worker sends HTTP/1.1 `CONNECT` over the encrypted mesh.
  The gateway permits TCP tunnels only to port 443 unless the grant lists
  other ports. The grant checks the requested host and port. [Envoy CONNECT support](https://www.envoyproxy.io/docs/envoy/v1.40.2/intro/arch_overview/http/upgrades#connect-support)
- For plaintext HTTP to port 80, set `allowHttp = true` on the grant and use
  its URL as `http_proxy`. The same destination policy applies.

Webhook URLs can use other ports. List each one in the grant's `ports` to
allow HTTPS on it and, with `allowHttp`, plain HTTP on it too. Set
`allPorts = true` to lift the port restriction entirely. Both apply beside
the default ports, and every tunnel still goes through the address filter.

Have the worker validate customer URLs and redirect targets, sign deliveries,
and handle retries.

Each grant takes Envoy's own fields under `envoy`, for the messages that
the proxy makes for it. The proxy sets the fields that carry its routing,
address filter and TLS itself, and refuses those.

| Group | Envoy message | Examples |
|---|---|---|
| `httpConnectionManager` | `HttpConnectionManager` | `access_log`, `stream_idle_timeout`, `request_headers_timeout`, `max_request_headers_kb` |
| `cluster` | `Cluster` | `connect_timeout`, `circuit_breakers`, `per_connection_buffer_limit_bytes` |
| `dnsCache` | `DnsCacheConfig` | `max_hosts`, `host_ttl`, `dns_query_timeout`, `dns_refresh_rate`, `typed_dns_resolver_config` |

The proxy resolves names with getaddrinfo, on 10 threads with 3 retries. A
grant's `typed_dns_resolver_config` replaces that whole.

Forward proxy grants decrypt HTTPS by default with the egress's CA, which
the worker trusts. The gateway needs `idr.envoy.caSecret`. The egress CA
can sign for any DNS name. Hostname grants use certificates issued for their
configured names, and `allowPublic` grants obtain them on demand.

The gateway requires the TLS server name and decrypted request hostname to
match the CONNECT hostname, and the request port to match the CONNECT port.
It also checks the grant's destinations and applies the worker's
`idr.envoy.gateways.outbound.egress.coraza`, then connects to the destination over TLS and verifies
its certificate against
`idr.forwardProxy.caBundle`, the system's CAs by default. Envoy uses the TLS
ClientHello to check for a server name and an HTTP protocol in ALPN, and also
accepts HTTPS clients that omit ALPN. Set `tlsPassthrough = true` to pass
unmatched tunnels through uninspected. Set `tls = false` to tunnel TLS
directly to the destination, including for clients that pin certificates
or present their own.

Set `tlsVerifyUpstream = false` on a decrypting grant to skip the origin's
certificate chain and hostname checks. The upstream connection is encrypted
without authenticating the origin. The worker verifies the certificate that
the egress CA issues for the requested hostname.

For a single grant, `idr.envoy.gateways.outbound.egress.forwardProxy` accepts the same settings and
provides `idr.envoy.gateways.outbound.egress.forwardProxy.url`. Its `port` must match
`idr.forwardProxy.port` on the gateway.

#### Share a grant with local programs

Use `exposeTo` on a client to give programs in other
[network namespaces](../network/README.md#place-a-service) a loopback
listener. For example, a machine that requests [OIDC tokens](../oidc-tokens/README.md)
can use a mesh client without a program of its own.

```nix
# nix/role/ci/flake-module.nix
idr.meta.roles.ci.hostId = "dddddddddddd";
```

```nix
# nix/role/ci/nixos-module.nix
top: {config, lib, ...}: let
  meta = top.self.idr.meta.roles.ci;
  cfg = config.idr.roles.${meta.name};
  grant = config.system.services."host-${meta.id}".idr.envoy.gateways.outbound.egress.forwardProxy;
in {
  # ... generated role declarations
  imports = [top.inputs.idr.modules.nixos.oidc-tokens];

  config = lib.mkIf cfg.enable {
    system.services."host-${meta.id}" = {
      imports = [top.inputs.idr.modules.service.envoy-gateways];
      idr.mesh.id = meta.hostId;
      idr.envoy.gateways.outbound = {
        id = top.self.idr.meta.roles.webhook-egress.webhookEgressId;
        psk = {sopsFile = ./host-psk.enc.json; key = "psk"; generate.wireguard.psk = true;};
        egress.listeners = [];
        egress.forwardProxy = {
          hostnames = ["auth.example.com"];
          tls = false;
          exposeTo = ["root"];
          passwords = [{sopsFile = ./proxy.enc.json; key = "password"; generate.password = {};}];
        };
      };
    };
    idr.oidc-tokens."ci-${meta.id}" = {
      # ... issuer, client and files
      proxy = grant.exposed.root.environment;
    };
  };
}
```

Import the `host` service's `idr.envoy.gateways.outbound.module` on the
gateway. Both machines need the password source. Give clients the `environment` or
`url` [secret](../secrets/README.md#use-a-secret). The environment
excludes [transparent proxy names](../network/README.md#proxy-individual-sockets)
from the forward proxy. With TLS inspection, clients also need to trust
the gateway CA.

Clients use the first password. With `generate.password` or
`generate.random` the gateway also accepts the next value and retains
the previous one for two days. Deploy the initial set before the first
[rotation](../../docs/key-rotation.md#generated-secrets). For a gateway
in a different project, declare `nextOf` in the owning project too.
For manual
passwords, deploy with the new one second, deploy with it first, then
remove the old one.

#### Add an API key at the egress

The egress can use Envoy's `credential_injector` filter to add an API key
from `idr.envoy.gateways.outbound.egress.secrets` when forwarding the application's requests.
Envoy uses the secret as the entire `Authorization` header value. For a bearer
token, the role uses the template `Bearer $KEY`. Here the `api-client` module
configures the egress for an application that calls `http://api.openai.com`.

```nix
# nix/api-client/flake-module.nix
top: {
  flake.modules.service.api-client = {config, ...}: {
    imports = [top.inputs.idr.modules.service.envoy-gateways];
    config = {
      # ... application process
      idr.envoy.gateways.outbound.egress = let
        typed = type: {"@type" = "type.googleapis.com/envoy.extensions.${type}";};
      in {
        domains = ["api.openai.com"];
        envoy.resources.listeners = [{
          name = "http";
          filter_chains = [{
            # Only connections from this application may use its API key.
            name = "${config.idr.mesh.id}-openai";
            filters = [{
              name = "envoy.filters.network.http_connection_manager";
              typed_config =
                typed "filters.network.http_connection_manager.v3.HttpConnectionManager"
                // {
                  stat_prefix = config.idr.mesh.id;
                  rds.route_config_name = config.idr.mesh.id;
                  http_filters = [
                    {
                      name = "envoy.filters.http.credential_injector";
                      typed_config =
                        typed "filters.http.credential_injector.v3.CredentialInjector"
                        // {
                          overwrite = true;
                          credential = {
                            name = "envoy.http.injected_credentials.generic";
                            typed_config =
                              typed "http.injected_credentials.generic.v3.Generic"
                              // {credential.name = "${config.idr.mesh.id}-openai";};
                          };
                        };
                    }
                    {
                      name = "envoy.filters.http.router";
                      typed_config = typed "filters.http.router.v3.Router";
                    }
                  ];
                };
            }];
          }];
        }];
        # ... route table named config.idr.mesh.id and HTTPS cluster for api.openai.com
      };
    };
  };
}
```

In the deployment project, the `api-access` role supplies the key for its
`api-worker` service. The inner `config.idr.mesh.id` is the service's mesh ID.

```nix
# nix/role/api-access/nixos-module.nix
top: {config, lib, ...}: let
  meta = top.self.idr.meta.roles.api-access;
  cfg = config.idr.roles.${meta.name};
in {
  # ... generated role declarations

  config = lib.mkIf cfg.enable {
    system.services."api-worker-${meta.id}" = {config, ...}: {
      imports = [top.self.modules.service.api-client];
      # ... mesh ID, egress ID and pre-shared key
      idr.envoy.gateways.outbound.egress.secrets."${config.idr.mesh.id}-openai" = {
        template = "Bearer $KEY";
        secrets.KEY = {sopsFile = ./openai.enc.json; key = "key";};
      };
    };
  };
}
```

### Example: an ingress for a public status page

The `ops-services` project provides a reusable module called `uptime-monitor`
that runs [Gatus](https://github.com/TwiN/gatus). In the deployment project,
the `monitoring` role imports that module and creates a service named
`public-status`. The ingress serves its status page at `status.example.com`.

In `ops-services`, export `uptime-monitor` from a flake-parts module.

```nix
# nix/uptime-monitor/flake-module.nix in ops-services
top: {
  flake.modules.service.uptime-monitor = {config, lib, systemdPackage, ...}: let
    cfg = config.uptime-monitor;
    pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
    name = "${config.idr.mesh.id}-dashboard";
    settings = (pkgs.formats.yaml {}).generate "gatus.yaml" {
      web = {address = "[::]"; port = cfg.port;};
      endpoints = map (host: {
        name = host;
        url = "https://${host}/health";
        interval = "1m";
        conditions = ["[STATUS] == 200"];
      }) cfg.checkHosts;
    };
  in {
    imports = [top.inputs.idr.modules.service.envoy-gateways];

    options.uptime-monitor = {
      dashboardDomain = lib.mkOption {type = lib.types.str;};
      checkHosts = lib.mkOption {type = lib.types.listOf lib.types.str;};
      port = lib.mkOption {type = lib.types.port; default = 8080;};
    };

    config = {
      process.argv = [(lib.getExe pkgs.gatus)];
      systemd.service = {
        environment.GATUS_CONFIG_PATH = toString settings;
        serviceConfig.DynamicUser = true;
      };

      # Allow the ingress to connect to the dashboard port.
      idr.mesh.peers.${config.idr.envoy.gateways.public.id}.inbound.http = {proto = "tcp"; port = cfg.port;};

      # For the ingress: a virtual host in its route table, and a cluster.
      idr.envoy.gateways.public.ingress.envoy.resources = {
        routes = [{
          name = config.idr.envoy.gateways.public.ingress.routes;
          virtual_hosts = [{
            inherit name;
            domains = [cfg.dashboardDomain];
            routes = [{match.prefix = "/"; route.cluster = name;}];
          }];
        }];
        clusters = [{
          inherit name;
          type = "STRICT_DNS";
          dns_lookup_family = "V6_ONLY";
          per_connection_buffer_limit_bytes = 32768;
          load_assignment = {
            cluster_name = name;
            endpoints = [{
              lb_endpoints = [{
                endpoint.address.socket_address = {
                  address = "${config.idr.mesh.id}.mesh";
                  port_value = cfg.port;
                };
              }];
            }];
          };
        }];
      };
    };
  };
}
```

The `monitoring` role chooses the dashboard's public hostname, the hosts Gatus
checks, and the ingress that serves the page. Set `idr.envoy.gateways.public.ingress.certificates`
to include the [certificate declaration](../idr/certs/README.md) for `status.example.com`.

```nix
# nix/role/monitoring/flake-module.nix
idr.meta.roles.monitoring.publicStatusId = "a1a1a1a1a1a1";

# nix/role/ingress/flake-module.nix
idr.meta.roles.ingress.ingressId = "b2b2b2b2b2b2";
```

```nix
# nix/role/monitoring/nixos-module.nix
top: {config, lib, ...}: let
  meta = top.self.idr.meta.roles.monitoring;
  cfg = config.idr.roles.${meta.name};
in {
  key = toString ./nixos-module.nix;
  options.idr.roles.${meta.name}.enable = lib.mkEnableOption "the monitoring role";

  config = lib.mkIf cfg.enable {
    system.services."public-status-${meta.id}" = {
      imports = [top.inputs.ops-services.modules.service.uptime-monitor];
      idr.mesh.id = meta.publicStatusId;
      uptime-monitor = {
        dashboardDomain = "status.example.com";
        checkHosts = ["api.example.com" "auth.example.com"];
      };
      idr.envoy.gateways.public = {
        id = top.self.idr.meta.roles.ingress.ingressId;
        psk = {sopsFile = ./ingress-psk.enc.json; key = "psk"; generate.wireguard.psk = true;};
        # The monitoring role declares this certificate in its flake-module.nix.
        ingress.certificates = [top.config.idr.secrets."tls-${meta.id}".certificate];
      };
    };
  };
}
```

The ingress uses the domain names recorded in the certificate's JSON SOPS file
to select the certificate during the TLS handshake. The ingress machine can
decrypt the entire SOPS files used for the pre-shared key, certificate, and
`idr.envoy.gateways.public.ingress.secrets`. Keep unrelated secrets in separate files. If a source
uses `exec`, the gateway runs the command on its own machine.

Within the same project, IDR automatically adds each gateway machine as a
recipient of the role's SOPS files it reads. For an ingress or egress
in another project, explicitly list its machines in `recipientMachines` on
each [SOPS source](../secrets/README.md#secrets-in-module-options) it reads
and on each [certificate declaration](../idr/certs/README.md) it uses. For a
generated secret, set `recipientMachines` on each input that specifies
`sopsFile`. When a recipient changes,
[update the affected encrypted files](../../docs/mk-role.md#roles-from-another-repository)
before deployment.

If the gateway project names the application's deployment flake input
`application`, use the corresponding path in the gateway service's `imports` list.
The application cannot read the metadata of a project that has it as an
input: declare the gateway's mesh ID in the application's role, and read it
in the gateway's role as
`top.inputs.application.idr.meta.roles.monitoring.ingressId`.
Let that input follow the gateway project's IDR, as in
`inputs.application.inputs.idr.follows = "idr"`.

- For the ingress, use `top.inputs.application.nixosConfigurations.monitor-1.config.system.services."public-status-${top.inputs.application.idr.meta.roles.monitoring.id}".idr.envoy.gateways.public.module`.
- For the egress, use `top.inputs.application.nixosConfigurations.monitor-1.config.system.services."public-status-${top.inputs.application.idr.meta.roles.monitoring.id}".idr.envoy.gateways.outbound.module`.

In this example, the ingress and `monitor-1` belong to the same deployment
project. The ingress role imports the module generated by `public-status`
from `monitor-1`'s NixOS configuration. It terminates TLS and publishes port
443 over both TCP and UDP, with HTTP/3 on UDP. The ingress also supplies a
`*.example.com` certificate for applications on matching subdomains that do
not supply their own certificate. Declare `wildcard-<role-id>` in the ingress
role's `flake-module.nix` with [`generate.acme`](../idr/certs/README.md)
and a DNS challenge for `*.example.com`.

When a visitor opens `status.example.com`, the listener selects the status
page's certificate during the TLS handshake, then uses the shared `https`
route table to send the request to Gatus.

```nix
# nix/role/ingress/nixos-module.nix
top: {config, lib, ...}: let
  meta = top.self.idr.meta.roles.ingress;
  cfg = config.idr.roles.${meta.name};
in {
  # ... generated role declarations

  config = lib.mkIf cfg.enable {
    system.services."ingress-${meta.id}" = {config, lib, ...}: let
      typed = type: {"@type" = "type.googleapis.com/envoy.extensions.${type}";};
      wildcard = "${config.idr.mesh.id}-wildcard";
      # The certificate and its key, in one file.
      pem = config.idr.secrets.wildcard-tls;
      certificates = lib.filter (secret: secret ? tls_certificate) config.idr.envoy.resources.secrets;
      commonTlsContext = secret: {tls_certificate_sds_secret_configs = [{inherit (secret) name;}];};
      # The requested domain (SNI) picks the filter chain of its certificate.
      # The ingress role supplies the wildcard match below. Each imported
      # application adds matches for its idr.envoy.gateways.public.ingress.certificates.
      byDomain.matcher_tree = {
        input = {
          name = "server-name";
          typed_config = typed "matching.common_inputs.network.v3.ServerNameInput";
        };
        custom_match = {
          name = "domains";
          typed_config = {
            "@type" = "type.googleapis.com/xds.type.matcher.v3.ServerNameMatcher";
            domain_matchers = [{
              domains = ["*.example.com"];
              on_match.action = {
                name = wildcard;
                typed_config = {"@type" = "type.googleapis.com/google.protobuf.StringValue"; value = wildcard;};
              };
            }];
          };
        };
      };
      manager = options: {
        name = "envoy.filters.network.http_connection_manager";
        typed_config =
          typed "filters.network.http_connection_manager.v3.HttpConnectionManager"
          // {
            # Requests are internal by the client's address, not by an
            # X-Forwarded-For that it sends.
            use_remote_address = true;
            # As Envoy's edge proxy best practices recommend.
            request_headers_timeout = "10s";
            normalize_path = true;
            merge_slashes = true;
            path_with_escaped_slashes_action = "UNESCAPE_AND_REDIRECT";
            common_http_protocol_options.headers_with_underscores_action = "REJECT_REQUEST";
            http2_protocol_options = {
              max_concurrent_streams = 100;
              initial_stream_window_size = 65536;
              initial_connection_window_size = 1048576;
            };
            rds.route_config_name = "https";
            http_filters = [{
              name = "envoy.filters.http.router";
              typed_config = typed "filters.http.router.v3.Router";
            }];
          }
          // options;
      };
    in {
      imports = [
        top.inputs.idr.modules.service.envoy
        top.self.nixosConfigurations.monitor-1.config.system.services."public-status-${top.self.idr.meta.roles.monitoring.id}".idr.envoy.gateways.public.module
      ];
      idr.mesh.id = meta.ingressId;
      idr.network.links.physical.publish = {
        http = {proto = "tcp"; port = config.idr.envoy.httpRedirect.port; sources = top.idr-lib.allNetworks;};
        https = {proto = "tcp"; port = 443; sources = top.idr-lib.allNetworks;};
        http3 = {proto = "udp"; port = 443; sources = top.idr-lib.allNetworks;};
      };
      idr.secrets.wildcard-tls.combinedPemOf =
        top.config.idr.secrets."wildcard-${meta.id}";

      idr.envoy.resources = {
        # Each with a filter chain for each certificate, named after it.
        listeners = [
          {
            name = "https";
            address.socket_address = {address = "::"; port_value = 443; ipv4_compat = true;};
            per_connection_buffer_limit_bytes = 32768;
            listener_filters = [{
              name = "envoy.filters.listener.tls_inspector";
              typed_config = typed "filters.listener.tls_inspector.v3.TlsInspector";
            }];
            filter_chain_matcher = byDomain;
            filter_chains = map (secret: {
              inherit (secret) name;
              transport_socket = {
                name = "envoy.transport_sockets.tls";
                typed_config = typed "transport_sockets.tls.v3.DownstreamTlsContext" // {
                  common_tls_context = commonTlsContext secret // {alpn_protocols = ["h2" "http/1.1"];};
                };
              };
              filters = [(manager {
                stat_prefix = "https";
              })];
            }) certificates;
          }
          {
            name = "http3";
            address.socket_address = {protocol = "UDP"; address = "::"; port_value = 443; ipv4_compat = true;};
            udp_listener_config = {
              quic_options = {};
              downstream_socket_config.prefer_gro = true;
            };
            filter_chain_matcher = byDomain;
            filter_chains = map (secret: {
              inherit (secret) name;
              transport_socket = {
                name = "envoy.transport_sockets.quic";
                typed_config =
                  typed "transport_sockets.quic.v3.QuicDownstreamTransport"
                  // {downstream_tls_context.common_tls_context = commonTlsContext secret;};
              };
              filters = [(manager {
                stat_prefix = "http3";
                codec_type = "HTTP3";
                http3_protocol_options = {};
              })];
            }) certificates;
          }
        ];
        # Applications add virtual hosts. Alt-Svc tells clients about HTTP/3.
        routes = [{
          name = "https";
          request_headers_to_add = [{
            header = {key = "x-real-ip"; value = "%DOWNSTREAM_REMOTE_ADDRESS_WITHOUT_PORT%";};
            append_action = "OVERWRITE_IF_EXISTS_OR_ADD";
          }];
          response_headers_to_add = [{header = {key = "alt-svc"; value = "h3=\":443\"; ma=86400";};}];
        }];
        # Applications add their certificates.
        secrets = [{
          name = wildcard;
          tls_certificate = {certificate_chain = pem; private_key = pem;};
        }];
      };
    };
  };
}
```

Both listeners use `rds.route_config_name = "https"` to select the shared
route table. Each filter chain names its certificate in
`tls_certificate_sds_secret_configs`. When `rds.route_config_name` names a table
in `idr.envoy.resources.routes`, leave `rds.config_source` unset. IDR points
Envoy to the file it loads and watches for updates. IDR also supplies an
omitted `sds_config` for a certificate reference that names an entry in
`idr.envoy.resources.secrets`.

The ingress prefers an exact hostname match over a wildcard. It presents the
status page's certificate for `status.example.com` and the `*.example.com`
certificate for other matching names, such as `docs.example.com`. If the
client sends no server name or the name matches no filter chain, the TLS
handshake fails.

For connections from other machines, the ingress sees the client's address on
its [published ports](../network/README.md#publish-ports). The shared `https`
route table sets `X-Real-IP` to that address on requests to applications,
overwriting any value the client supplied.

Importing the application's ingress module enables `idr.envoy.httpRedirect`
by default. It creates a listener and route table named `http` to redirect
requests to HTTPS. The ingress role publishes TCP port 80 with `publish.http`.
Omit that entry to keep the listener private. To disable the listener too,
set `idr.envoy.httpRedirect.enable = false` in the `ingress` service.

To serve `/health` over plain HTTP, `uptime-monitor` adds a virtual host for
`status.example.com` to the `http` route table. Its first route forwards
`/health` to Gatus. Its last route redirects every other path to HTTPS.

```nix
# nix/uptime-monitor/flake-module.nix in ops-services
top: {
  flake.modules.service.uptime-monitor = {config, lib, systemdPackage, ...}: let
    cfg = config.uptime-monitor;
    name = "${config.idr.mesh.id}-dashboard";
    # ...
  in {
    # ... imports and options
    config = {
      # ...
      idr.envoy.gateways.public.ingress.envoy.resources = {
        # ... clusters
        routes = [
          # ... existing https route table
          {
            name = "http";
            virtual_hosts = [{
              name = "${name}-http";
              domains = [cfg.dashboardDomain];
              routes = [
                {match.path = "/health"; route.cluster = name;}
                {match.prefix = "/"; redirect.https_redirect = true;}
              ];
            }];
          }
        ];
      };
    };
  };
}
```

#### Sizing the ingress

Use `idr.envoy.overload_manager` to cap incoming connections and control how
the ingress responds to memory pressure. Size the heap and connection limits
for the machine. At 95% of the example's 1 GiB heap limit, Envoy tries to
return unused heap memory to the operating system. At 98%, it responds to new
HTTP requests with `503 Service Unavailable`.
This example sets a limit of 25,000 simultaneous downstream connections per
ingress instance.

```nix
# nix/role/ingress/nixos-module.nix, in the ingress service
idr.envoy.overload_manager = {
  refresh_interval = "0.25s";
  resource_monitors = [
    {
      name = "envoy.resource_monitors.fixed_heap";
      typed_config =
        typed "resource_monitors.fixed_heap.v3.FixedHeapConfig"
        // {max_heap_size_bytes = 1024 * 1024 * 1024;};
    }
    {
      name = "envoy.resource_monitors.global_downstream_max_connections";
      typed_config =
        typed "resource_monitors.downstream_connections.v3.DownstreamConnectionsConfig"
        // {max_active_downstream_connections = 25000;};
    }
  ];
  actions = [
    {
      name = "envoy.overload_actions.shrink_heap";
      triggers = [{name = "envoy.resource_monitors.fixed_heap"; threshold.value = 0.95;}];
    }
    {
      name = "envoy.overload_actions.stop_accepting_requests";
      triggers = [{name = "envoy.resource_monitors.fixed_heap"; threshold.value = 0.98;}];
    }
  ];
};
```

The example uses a 32 KiB per-connection buffer limit on both the HTTPS
listener and the dashboard cluster. For guidance on overload actions, timeouts,
path handling, and HTTP/2 limits, see
[Envoy's edge proxy best practices](https://www.envoyproxy.io/docs/envoy/latest/configuration/best_practices/edge).

### Example: health checks through an egress

Gatus checks `https://api.example.com/health` and
`https://auth.example.com/health`. Inside `public-status`, both hostnames resolve
to the egress's mesh address because they are listed in `idr.envoy.gateways.outbound.egress.domains`.
The egress presents the certificate for the requested host and opens
its own HTTPS connection to that host.

In the same `uptime-monitor` module, declare an `outbound` gateway
alongside the `public` gateway. This example adds one filter chain to the egress's
`https` listener for each hostname in `checkHosts`.
Envoy selects a chain when the connection comes from `public-status`, which
defines it, and the TLS server name matches that chain's hostname. The route
table forwards only `/health`.

```nix
# nix/uptime-monitor/flake-module.nix in ops-services
top: {
  flake.modules.service.uptime-monitor = {config, lib, systemdPackage, ...}: let
    cfg = config.uptime-monitor;
    name = "${config.idr.mesh.id}-dashboard";
    # ...
  in {
    # ... imports and options
    config = {
      # ...
      idr.envoy.gateways.outbound.egress = let
        typed = type: {"@type" = "type.googleapis.com/envoy.extensions.${type}";};
        cluster = domain: "${name}-${domain}";
        manager = {
          name = "envoy.filters.network.http_connection_manager";
          typed_config =
            typed "filters.network.http_connection_manager.v3.HttpConnectionManager"
            // {
              stat_prefix = name;
              rds.route_config_name = name;
              http_filters = [{
                name = "envoy.filters.http.router";
                typed_config = typed "filters.http.router.v3.Router";
              }];
            };
        };
      in {
        domains = cfg.checkHosts;
        tls = cfg.checkHosts;
        listeners = ["https"];
        envoy.resources = {
          listeners = [{
            name = "https";
            filter_chains = map (domain: {
              name = cluster domain;
              filter_chain_match.server_names = [domain];
              transport_socket = {
                name = "envoy.transport_sockets.tls";
                typed_config =
                  typed "transport_sockets.tls.v3.DownstreamTlsContext"
                  // {common_tls_context.tls_certificate_sds_secret_configs = [{name = "tls:${domain}";}];};
              };
              filters = [manager];
            }) cfg.checkHosts;
          }];
          routes = [{
            inherit name;
            virtual_hosts = map (domain: {
              name = cluster domain;
              domains = [domain];
              routes = [{match.path = "/health"; route.cluster = cluster domain;}];
            }) cfg.checkHosts;
          }];
          # Verify each upstream host against the system's certificates,
          # which Envoy watches as a secret.
          secrets = [{
            name = "${name}-system-ca";
            validation_context.trusted_ca.filename = "/etc/ssl/certs/ca-certificates.crt";
          }];
          clusters = map (domain: {
            name = cluster domain;
            type = "LOGICAL_DNS";
            load_assignment = {
              cluster_name = cluster domain;
              endpoints = [{
                lb_endpoints = [{
                  endpoint.address.socket_address = {address = domain; port_value = 443;};
                }];
              }];
            };
            transport_socket = {
              name = "envoy.transport_sockets.tls";
              typed_config =
                typed "transport_sockets.tls.v3.UpstreamTlsContext"
                // {
                  sni = domain;
                  common_tls_context.combined_validation_context = {
                    default_validation_context.match_typed_subject_alt_names = [{san_type = "DNS"; matcher.exact = domain;}];
                    validation_context_sds_secret_config.name = "${name}-system-ca";
                  };
                };
            };
          }) cfg.checkHosts;
        };
      };
    };
  };
}
```

In the `monitoring` role, set `public-status`'s `idr.envoy.gateways.outbound.id` to the egress
service's mesh ID and supply the pre-shared key for that connection.

```nix
# nix/role/egress/flake-module.nix
idr.meta.roles.egress.egressId = "c3c3c3c3c3c3";
```

```nix
# nix/role/monitoring/nixos-module.nix, in the public-status service
idr.envoy.gateways.outbound = {
  id = top.self.idr.meta.roles.egress.egressId;
  psk = {sopsFile = ./egress-psk.enc.json; key = "psk"; generate.wireguard.psk = true;};
};
```

The egress role defines the HTTPS listener with a TLS inspector to read the
requested server name. The role allows outbound TCP connections to port 443,
supplies the egress CA passphrase through `idr.envoy.caSecret`, and imports
the egress module generated by `public-status` on `monitor-1`.

```nix
# nix/role/egress/nixos-module.nix
top: {config, lib, ...}: let
  meta = top.self.idr.meta.roles.egress;
  cfg = config.idr.roles.${meta.name};
in {
  # ... generated role declarations

  config = lib.mkIf cfg.enable {
    system.services."egress-${meta.id}" = {config, ...}: {
      imports = [
        top.inputs.idr.modules.service.envoy
        top.self.nixosConfigurations.monitor-1.config.system.services."public-status-${top.self.idr.meta.roles.monitoring.id}".idr.envoy.gateways.outbound.module
      ];
      idr.mesh.id = meta.egressId;
      idr.network = {
        dns.upstream = "physical";
        links.physical.routes = top.idr-lib.uplinkRoutes {https = {proto = "tcp"; port = 443;};};
      };
      idr.secrets.egress-ca = {sopsFile = ./egress-ca.enc.json; key = "passphrase"; generate.password = {};};
      idr.envoy = {
        # Use the same long, randomly generated, single-line passphrase on every egress instance.
        caSecret = config.idr.secrets.egress-ca;
        resources.listeners = [{
          name = "https";
          address.socket_address = {address = "::"; port_value = 443;};
          listener_filters = [{
            name = "envoy.filters.listener.tls_inspector";
            typed_config."@type" = "type.googleapis.com/envoy.extensions.filters.listener.tls_inspector.v3.TlsInspector";
          }];
        }];
      };
    };
  };
}
```

### Merging

IDR merges definitions that target the same Envoy configuration. A gateway
combines its own `idr.envoy` with the `ingress.envoy` and `egress.envoy`
contributions from each named gateway module it imports.

- Within each list of listeners, clusters, route tables, or secrets, entries
  with the same nonempty `name` merge. The same rule applies to `filter_chains`
  within one listener and `virtual_hosts` within one route table. Both the
  ingress and `public-status` define a route table named `https`. The merged
  table contains the ingress's header settings and the status page's virtual
  host.
- Other lists concatenate. In a server-name matcher's `domain_matchers` list,
  IDR keeps identical entries only once.
- Conflicting values for a scalar field, such as a listener's port, fail
  evaluation if they have the same winning priority. Use `lib.mkDefault` for
  a fallback, `lib.mkForce` to override ordinary definitions, or
  `lib.mkOverride` to set a priority explicitly. Lower numbers take precedence.
  These priorities also apply to named list elements. Use `lib.mkIf` to
  include a definition conditionally.

For an application-specific resource, a name such as
`${config.idr.mesh.id}-dashboard` helps avoid collisions. To extend an
existing resource, reuse its name, as `public-status` does with the `https`
route table.

### Secrets

- The **application's role** declares a secret source in the gateway entry's
  `ingress.secrets` or `egress.secrets`. Refer to it by name in the application's Envoy
  configuration, as in the [API key example](#add-an-api-key-at-the-egress).
- In the **gateway's own Envoy configuration**, use its local
  `config.idr.secrets.<name>` directly in data source fields.

### Mesh clusters

To forward requests to a service on the mesh, declare a cluster in
`idr.envoy.meshClusters`: its name, the peer's mesh ID and the port that the
peer serves.

```nix
# nix/role/orders/flake-module.nix
idr.meta.roles.orders.ordersId = "d4d4d4d4d4d4";
```

```nix
# nix/role/proxy/nixos-module.nix
top: {config, lib, ...}: let
  meta = top.self.idr.meta.roles.proxy;
  cfg = config.idr.roles.${meta.name};
  orders = top.self.idr.meta.roles.orders;
in {
  # ... generated role declarations

  config = lib.mkIf cfg.enable {
    system.services."proxy-${meta.id}" = {
      imports = [top.inputs.idr.modules.service.envoy];
      # ... mesh ID, listeners and a route to the cluster orders
      idr.mesh.peers.${orders.ordersId}.psk = {sopsFile = ./orders-psk.enc.json; key = "psk"; generate.wireguard.psk = true;};
      idr.envoy.meshClusters.orders = {
        peer = orders.ordersId;
        port = 8080;
      };
    };
  };
}
```

Envoy balances the cluster's requests over the peer's instances by their
[weights](../mesh/README.md#workload-details), and sends new requests only to
the instances that take new work, as their
[health checks](../mesh/README.md#health-checks-and-rolling-restarts) tell.
While none does, requests to the cluster fail with status 503. Set other
fields of the cluster, such as upstream TLS, in `idr.envoy.resources.clusters`
under the same name. An application behind an ingress declares the cluster
that leads to it in the gateway entry's `ingress.envoy.meshClusters`, with
`config.idr.mesh.id` as the peer.

A server that loses power can remain registered until its lease expires.
For HTTP, give the cluster a `connect_timeout` short enough to try another
replica within the client's deadline. Set the route's
`retry_policy.retry_on` to `"connect-failure,reset-before-request"` and use
the `envoy.retry_host_predicates.previous_hosts` predicate to prefer a
different replica. Active health checks can detect the outage earlier.

### Mesh certificates

Some peers identify their callers by their certificates, inside the mesh's
encryption. With `idr.envoy.meshTls.enable`, the service's
`idr.mesh.tls.caSecret` issues Envoy a
[mesh certificate](../mesh/README.md#certificates) with the SPIFFE ID
`meshTls.identity`. A peer admits Envoy by this ID. A listener or cluster
that names `meshTls.certificate` and `meshTls.validation` in its TLS context
presents the certificate and verifies the peer's, as this cluster does:

```nix
# In the proxy service, written as {config, ...}: { ... }
idr.secrets.proxy-ca = {sopsFile = ./proxy-ca.enc.json; key = "passphrase"; generate.password = {};};
idr.mesh.tls.caSecret = config.idr.secrets.proxy-ca;
# In place of the peer above.
idr.mesh.peers.${orders.ordersId} = {
  psk = {sopsFile = ./orders-psk.enc.json; key = "psk"; generate.wireguard.psk = true;};
  # The peer's authority, read again when it changes.
  trust = ["ca"];
  shared = ["ca"];
};
idr.envoy.meshTls.enable = true;
idr.envoy.resources.clusters = let
  inherit (config.idr.envoy) meshTls;
  cluster = key: {
    name = "orders";
    transport_socket = {
      name = "envoy.transport_sockets.tls";
      typed_config = {
        "@type" = "type.googleapis.com/envoy.extensions.transport_sockets.tls.v3.UpstreamTlsContext";
        common_tls_context = {
          tls_certificate_sds_secret_configs = [meshTls.certificate];
          combined_validation_context = {
            default_validation_context.match_typed_subject_alt_names = [{
              san_type = "URI";
              matcher.exact = "spiffe://${orders.ordersId}.mesh/orders";
            }];
            validation_context_sds_secret_config = meshTls.validation meshTls.bundles key;
          };
        };
      };
    };
  };
  # The key follows the cluster's whole configuration, its mesh cluster
  # included, so that a changed cluster reads the map anew.
  fields = [config.idr.envoy.meshClusters.orders (cluster "")];
  key = builtins.substring 0 16 (builtins.hashString "sha256" (builtins.toJSON fields));
in [(cluster key)];
```

Give `meshTls.validation` a SPIFFE bundle map: the mesh's map,
`meshTls.bundles`, or a file of another origin. Beside the map, name the
identities that may connect, as above. The map alone admits every
certificate of its trust domains. Envoy restarts when the mesh's map gains
its first trust domain or loses its last.

A listener names the same two values in its `DownstreamTlsContext`. Give each
listener and cluster a key of its own that follows its configuration, as the
cluster's key above does. Envoy can refuse a whole resource that shares a
key with another. Envoy finds the authority by the first URI of a
certificate, but matches the named identities against all its URIs. A
service's authority can sign any URI. So a listener that several services
reach distinguishes them by their source too. Give each service a filter
chain of its own, with
`filter_chain_match.direct_source_prefix_ranges = [(top.idr-lib.envoySourceRange {inherit (config.idr.mesh) ipv6Prefix; id = top.self.idr.meta.roles.orders.ordersId;})]`.
On a listener with `filter_chain_matcher`, the matcher selects the service's
chain by its direct source address instead.

### Metrics and traces

On a machine with a [telemetry collector](../telemetry/README.md), Envoy's
statistics are metrics of the service's source. Every 15 seconds Envoy's
supervisor reads the private admin socket and labels each series
with the service, as in `envoy_server_live{service="ingress-<role-id>"} 1`.

With an admin TCP listener on an IP address or `localhost`, the collector
scrapes `/stats/prometheus` every 15 seconds. The telemetry proxy allows
only that request on the admin port. Select the service with
`source="ingress-<role-id>"` for either transport. With
[Beyla](../alloy/README.md#ebpf-instrumentation) enabled on Envoy,
`IdrEnvoyServerErrors` detects sustained HTTP 5xx responses. The rule
requires more than five errors and more than 5% of requests to fail in
a five-minute window, for ten minutes.

Envoy can also send a span for each request that an HTTP connection manager
serves. Declare the traces on the service, add a cluster to the collector, and
name the cluster in the manager's tracer:

```nix
# nix/role/ingress/nixos-module.nix, in the let of the ingress service
telemetry = "${config.idr.mesh.id}-telemetry";

# In the typed_config of its manager
tracing.provider = {
  name = "envoy.tracers.opentelemetry";
  typed_config = {
    "@type" = "type.googleapis.com/envoy.config.trace.v3.OpenTelemetryConfig";
    grpc_service.envoy_grpc.cluster_name = telemetry;
    service_name = "ingress";
  };
};

# In the ingress service
idr.telemetry.traces.requests = {};
idr.envoy.resources.clusters = [{
  name = telemetry;
  type = "STATIC";
  typed_extension_protocol_options."envoy.extensions.upstreams.http.v3.HttpProtocolOptions" =
    typed "upstreams.http.v3.HttpProtocolOptions"
    // {explicit_http_config.http2_protocol_options = {};};
  load_assignment = {
    cluster_name = telemetry;
    endpoints = [{
      lb_endpoints = [{
        endpoint.address.socket_address = {
          address = "127.0.0.1";
          port_value = config.idr.telemetry.otlp.grpcPort;
        };
      }];
    }];
  };
}];
```

- In a namespace of Envoy's own, the collector takes OTLP on localhost, at
  `idr.telemetry.otlp.grpcPort`.
- Envoy continues the trace of a request that has a `traceparent` header, and
  starts one for a request without it. It passes `traceparent` on to the
  cluster that serves the request, so that the application's spans join the
  trace.
- Envoy traces every request. Set the manager's `tracing.random_sampling` to
  trace fewer.

### Deployments

Envoy configuration changes apply by reloading the running service. IDR
updates the running process or starts a new Envoy process that takes over its
listeners.

- If a deployment changes only `idr.envoy.resources` or secrets used
  exclusively by those resources, Envoy applies the changes without
  restarting. Envoy updates route tables and named secrets in
  `resources.secrets` without draining existing connections. Updating a cluster
  drains its upstream connection pools. Updating or removing a filter chain
  drains the client connections using that chain. Changing only the matcher
  affects new connections. Replacing the whole listener drains all its client
  connections. If a cluster or listener uses `config.idr.secrets.<name>`
  directly, changing the secret updates that cluster or listener, with the same
  draining behavior described above.
- IDR starts a new Envoy process to take over the listeners when the bootstrap
  configuration, a secret it uses, `idr.envoy.package`, or `idr.envoy.args`
  changes. Rotating the passphrase in `idr.envoy.caSecret` reloads the running
  service. If a deployment adds or renames a cluster in
  `idr.envoy.static_resources.clusters` and updates a route to use that name,
  only the new Envoy process can forward requests to that cluster. During a
  hot restart, the old Envoy process drains its connections. By default, it
  shuts down after 15 minutes, closing any connections still open. The
  following `idr.envoy.args` settings give connections 60 seconds to drain
  and set the old process's shutdown deadline to 90 seconds after the hot
  restart begins.

```nix
# nix/role/ingress/nixos-module.nix, in the ingress service
idr.envoy.args = ["--drain-time-s" "60" "--parent-shutdown-time-s" "90"];
```

Building the system validates the Envoy configuration with placeholders for
the files Envoy reads on the machine, so a typo fails the build. If the
configuration reads a file other than a certificate, key, session ticket key
or generic secret, the build leaves validation to the deployment.

During a reload, IDR validates the new configuration using the secrets on the
target machine, then waits for Envoy to apply it. The same checks run when
only a secret used by Envoy changes, whether it comes from SOPS or a local
generator.

- If validation fails, IDR stops the deployment before installing the new
  configuration. Envoy continues serving with its current configuration.
- A deployment also fails if the running Envoy rejects a resource after
  validation. For example, a listener can pass validation but fail to bind to
  an IP address the machine does not have. If Envoy rejects an update to an
  existing resource, its previous version stays active. A rejected new resource
  never becomes active. Other changes from the same deployment may already be
  serving traffic until automatic rollback restores the previous generation.
- If the replacement Envoy process fails to start during a hot restart, the
  deployment fails. The previous process continues serving traffic. Until you
  restart this Envoy service, the supervisor rejects further reloads before
  validation, even with a known-good configuration. For the example ingress,
  run `systemctl restart ingress-<role-id>.service`. The restart closes any
  connections still open on that instance.

IDR uses Envoy's admin interface to check that a deployment has taken effect.
The default address is the Unix socket `/run/idr-envoy-<unit>/admin`, here
`/run/idr-envoy-ingress-<role-id>/admin`. If
you set `idr.envoy.admin.address`, choose an address the service can reach.

The egress reloads daily to check its TLS certificates and renew any that
need it. If the reload fails, `idr_mesh_reload_failed` is `1`, and the
service journal gives the reason.

If you filter statistics with `idr.envoy.stats_config`, retain those ending
in `.version_text` or `.update_rejected`, along with
`listener_manager.listener_create_failure`, `cluster_manager.warming_clusters`,
and `listener_manager.total_listeners_warming`. IDR uses them to check that
Envoy accepted the updates and that listeners and clusters are ready.

If a deployment changes a systemd startup setting, such as the service's
sandbox, NixOS automatically drains and restarts the service to apply it.

For a configuration that takes Envoy longer to warm, such as one with many
clusters, raise `idr.envoy.applyTimeoutSeconds` and
`idr.envoy.startupTimeoutSeconds`.

When systemd stops or restarts the service, Envoy drains connections for
`idr.envoy.drainOnStop` seconds (5 by default). This gives active requests
time to finish and clients a chance to reconnect to another instance. When
Envoy stops, it closes any remaining connections, including WebSockets.

#### Rotate the egress CA

Update the passphrase in the secret referenced by `idr.envoy.caSecret` and
deploy it to every instance of the egress. Applications can keep running.
The egress cross-signs the new CA with an older CA, usually the previous one.
Applications that still trust only the older CA can keep connecting and load
the new CA at their next normal start. During the rollout, egress instances
with the old passphrase keep issuing certificates with the previous CA.

Once every egress instance issues with the new CA and every application
instance that trusts the egress has started with the new CA in its trust
bundle, the egress removes the older CAs and stops serving their
cross-certificates.

Run `idr-mesh status` on an egress machine to check rotation progress.
`holdouts` lists instances whose reports omit the new CA. An instance also
appears under `unlisted` if its report contains none of the egress's listed
CAs.

If the passphrase leaks, rotate it. For each application instance that trusts
the egress, wait until its `/etc/ssl/certs/ca-certificates.crt` contains the
new CA, then restart that instance. Once the old CA is gone from that
instance's trust bundle, restart the instance again so it stops trusting the
old CA.
