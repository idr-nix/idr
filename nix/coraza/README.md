## Coraza HTTP inspection

Set a Coraza policy on an application to inspect its HTTP traffic at a gateway.
An empty policy (`{}`) logs matches from the bundled OWASP Core Rule Set
(CRS). Set a default policy for the application, or enable inspection only on
selected routes.

| Application option | Traffic inspected |
|---|---|
| `idr.envoy.gateways.<name>.ingress.coraza` | Requests matching the application's routes on its Envoy ingress |
| `idr.envoy.gateways.<name>.egress.coraza` | Requests from the application's mesh range on its selected Envoy egress HTTP listeners |
| `idr.agentgateway.coraza` | Calls from the application's mesh range to HTTP routes, LLM endpoints and MCP endpoints on its agentgateway |

### Choose a policy by route

Set `corazaRoutes.<name>` alongside the application's `coraza` option. Use the
gateway route's `name`. Agentgateway's built-in endpoints use
`corazaEndpoints.llm` and `corazaEndpoints.mcp` instead.

| Entry | Effect |
|---|---|
| Omitted | Inherit the application's policy. |
| A policy | Replace the application's policy for this route. The replacement uses its own defaults and can enable inspection on its own. |
| `null` | Skip the application's inspection for this route. |

Any independently configured gateway route policy still applies. The gateway
skips the Coraza processor call when neither policy applies. An unnamed route
uses the application default.

For a latency-sensitive endpoint, set both body options to `false` on every
applicable policy so Coraza can inspect the headers and URL without buffering
bodies. The gateway still waits for those verdicts. Keep `responseBody = false`
on streaming routes so Coraza can release the response after the header check.

The examples use role modules. In a generated role, put the `system.services`
definitions inside its `config = lib.mkIf cfg.enable { ... };` block.
Comments starting with `# ...` mark existing settings omitted from the
examples. [Create a role](../../docs/mk-role.md).

### Inspect Envoy ingress and egress

Set the policies alongside the application's gateway IDs and keys. The ingress
logs CRS matches by default. Its named `events` route inspects headers and URLs
without buffering bodies, and `health` skips the application policy. The egress
rejects requests carrying `X-Development-Only` before Envoy adds upstream
credentials, with a bypass on its named `internal-status` route.

```nix
# nix/role/api-worker/nixos-module.nix
top: {config, ...}: {
  config.system.services = {
    api-worker = {config, ...}: {
      idr.secrets = {
        ingress-psk = {sopsFile = ./ingress-psk.enc.json; key = "psk"; generate.wireguard.psk = true;};
        egress-psk = {sopsFile = ./egress-psk.enc.json; key = "psk"; generate.wireguard.psk = true;};
      };
      imports = [top.inputs.idr.modules.service.envoy-gateways];
      idr.mesh.id = "aaaaaaaaaaaa";
      # ... application process
      idr.envoy.gateways.public = {
        id = "bbbbbbbbbbbb";
        psk = top.idr-lib.secretSourceOf config.idr.secrets.ingress-psk;
        # ... certificates and Envoy routes named "events" and "health"
        ingress.coraza = {};
        ingress.corazaRoutes = {
          events = {
            requestBody = false;
            responseBody = false;
          };
          health = null;
        };
      };
      idr.envoy.gateways.outbound = {
        id = "cccccccccccc";
        psk = top.idr-lib.secretSourceOf config.idr.secrets.egress-psk;
        # ... domains and envoy listener and route configuration
        egress.coraza = {
          mode = "block";
          crs = false;
          requestBody = false;
          afterCRS = [
            ''SecRule &REQUEST_HEADERS:X-Development-Only "@gt 0" "id:10001,phase:1,deny,status:403,log"''
          ];
        };
        egress.corazaRoutes.internal-status = null;
      };
    };
    public-ingress = {
      imports = [config.system.services.api-worker.idr.envoy.gateways.public.module];
      idr.mesh.id = "bbbbbbbbbbbb";
      # ... public listeners
    };
    api-egress = {
      imports = [config.system.services.api-worker.idr.envoy.gateways.outbound.module];
      idr.mesh.id = "cccccccccccc";
      # ... egress listeners, route named "internal-status", and upstream cluster
    };
  };
}
```

The gateway imports above refer to an application on the same machine.
Use the gateway setup guide for imports across machines.
Envoy can inspect plaintext HTTP and HTTPS where it terminates TLS. Encrypted
CONNECT tunnels and TLS passthrough keep their contents opaque.
[Envoy gateway setup](../envoy/README.md#gateways).

Use a unique route name among the application's contributed ingress routes or
the routes served by its selected egress listeners. An application policy and
a gateway policy on the same ingress route must agree when both apply.

Ingress inspection normally runs just before the terminal filter. Use
`idr.envoy.coraza.ingressBefore` to inspect requests before a filter that
can reply locally. Put filters that change the selected route before
inspection. The first matching name in each HTTP or upgrade chain wins.

For route-based egress inspection, put filters that change the selected route
before credential injection. Coraza selects the route before Envoy's first
credential injector or request mutation that uses `%SECRET(...)%`. When neither
filter is present, Coraza selects the route just before the terminal HTTP
filter. Callers using only their default policy are inspected before native
request filters.

To protect a gateway-defined route, set the policy by route table, virtual host
and route name on the Envoy service. If identical ingress routes make ownership
ambiguous, name the shared route and use this option. Leave
`idr.envoy.gateways.public.ingress.coraza` unset on the contributing applications. They can still
use `corazaRoutes` for the routes they own.

```nix
# nix/role/ingress/nixos-module.nix
top: {...}: {
  config.system.services.public-ingress = {
    imports = [top.inputs.idr.modules.service.envoy];
    idr.mesh.id = "bbbbbbbbbbbb";
    idr.envoy = {
      resources = {
        # ... HTTPS listener that uses the "https" route table
        # ... upstream cluster named "orders"
        routes = [{
          name = "https";
          virtual_hosts = [{
            name = "api";
            domains = ["api.example.test"];
            routes = [{
              name = "orders";
              match.prefix = "/orders";
              route.cluster = "orders";
            }];
          }];
        }];
      };
      coraza.ingressBefore = ["envoy.filters.http.local_ratelimit"];
      coraza.routes.https.api.orders = {
        mode = "block";
        files."waf/orders.conf" = ./waf/orders.conf;
        files."waf/words.txt" = ./waf/words.txt;
        afterCRS = ["Include waf/orders.conf"];
      };
    };
  };
}
```

### Inspect calls to agentgateway

If `chat` and `reporting` share a gateway and model, enable inspection for
`chat` in its service configuration. Give the built-in LLM endpoint a
header-only policy and skip the named `health` route. The gateway imports both
applications' modules on the same machine.

```nix
# nix/role/llm/nixos-module.nix
top: {config, ...}: {
  config.system.services = {
    chat = {config, ...}: {
      imports = [top.inputs.idr.modules.service.agentgateway];
      idr.secrets.gateway-psk = {sopsFile = ./chat-psk.enc.json; key = "psk"; generate.wireguard.psk = true;};
      idr.mesh.id = "dddddddddddd";
      # ... application process
      idr.agentgateway = {
        id = "eeeeeeeeeeee";
        psk = top.idr-lib.secretSourceOf config.idr.secrets.gateway-psk;
        # ... names and other client settings
        coraza = {mode = "block";};
        corazaRoutes.health = null;
        corazaEndpoints.llm = {
          mode = "block";
          requestBody = false;
          responseBody = false;
        };
      };
    };
    reporting = {config, ...}: {
      imports = [top.inputs.idr.modules.service.agentgateway];
      idr.secrets.gateway-psk = {sopsFile = ./reporting-psk.enc.json; key = "psk"; generate.wireguard.psk = true;};
      idr.mesh.id = "ffffffffffff";
      # ... application process
      idr.agentgateway = {
        id = "eeeeeeeeeeee";
        psk = top.idr-lib.secretSourceOf config.idr.secrets.gateway-psk;
        # ... names and other client settings
      };
    };
    llm-gateway = {
      imports = [
        top.inputs.idr.modules.service.agentgateway-server
        config.system.services.chat.idr.agentgateway.module
        config.system.services.reporting.idr.agentgateway.module
      ];
      idr.mesh.id = "eeeeeeeeeeee";
      # ... idr.agentgateway-server gateways, LLM models, and HTTP route named "health"
    };
  };
}
```

Coraza sees the request from `chat` before agentgateway rewrites it or adds
provider credentials, and the response that `chat` receives. The management UI
uses its own access policies.

Use unique names from the gateway's top-level HTTP `routes` for
`corazaRoutes`. A policy on a route that delegates also applies to its
delegated traffic. An endpoint policy covers the whole built-in LLM or MCP
endpoint. To select distinct policies, expose the APIs on separate named
HTTP routes.

When an ingress forwards requests to agentgateway, they all arrive from the
ingress's mesh address. To inspect a named HTTP route for all callers, add
`coraza.routes.<name>` beside `routes` inside the gateway's
`idr.agentgateway-server` block, and `coraza.endpoints.llm` or
`coraza.endpoints.mcp` for a built-in endpoint. If both policies apply,
either can block the exchange.
[Agentgateway setup](../agentgateway/README.md#applications).

### Configure a policy

| Option | Default | Effect |
|---|---|---|
| `mode` | `"detect"` | Log rule matches. Set to `"block"` to enforce disruptive rule actions. |
| `crs` | `true` | Load the bundled OWASP CRS. |
| `beforeCRS` | `[]` | Load SecLang directives in order before CRS. |
| `afterCRS` | `[]` | Load SecLang directives in order after CRS, including rule exclusions. |
| `requestBody` | `true` | Buffer and inspect the request body. |
| `responseBody` | `false` | Buffer and inspect the response body. |
| `requestBodyLimit`, `responseBodyLimit` | 1 MiB | The most of a body that the policy inspects, in bytes. |
| `requestBodyLimitAction`, `responseBodyLimitAction` | by `mode` | `"Reject"` refuses a body above the limit. `"ProcessPartial"` inspects it up to the limit and forwards all of it. |
| `failureMode` | by `mode` | `"open"` lets traffic through while the processor does not answer, and `"closed"` rejects it. |
| `files` | `{}` | Rule files and the data that their rules read, from the Nix store. |

An active policy inspects request and response headers. For each enabled body,
detection mode inspects up to the limit and forwards the original body, subject to
gateway limits. Blocking mode rejects bodies that exceed the inspection limit.
If the gateway loses its connection to the processor, detection mode allows
traffic through and blocking mode rejects it. The limit actions and
`failureMode` replace these defaults.

Name rule files `*.conf` and load each with its own `Include`, as in the
gateway route example. Declare every file that a rule file reads in `files`
too. A rule file names its data and further rule files relative to itself:
`@pmFromFile words.txt` in `waf/orders.conf` reads `waf/words.txt`.

### Set body limits and preserve streaming

On Envoy, the listener's `per_connection_buffer_limit_bytes` can lower the
inspection limit. A 32 KiB buffer limits what detection mode sees. With full
buffering, Envoy can return HTTP 413 for a larger request or HTTP 500 for a
larger response. Set the listener buffer to at least the policy's limit:
`1048576` bytes allow the default 1 MiB. [Envoy ingress example](../envoy/README.md#example-an-ingress-for-a-public-status-page).
For HTTP/2 and HTTP/3, Envoy also holds a buffered body to the stream's
`initial_stream_window_size` (in `http2_protocol_options`, or
`quic_protocol_options` for HTTP/3). A listener that lowers it, as the ingress
example does, needs it raised to the policy's limit too.
On agentgateway, raise `frontendPolicies.http.maxBufferSize` in the gateway's
`idr.agentgateway-server` likewise for a limit above its default of 2 MiB
(32 MiB for LLM requests).

A deployment that changes the processor or `idr.coraza.port` starts the new
processor beside the earlier one, which serves until the new one is ready
and then finishes its requests. After a port change, the gateway's requests
and connections from before it can still use the earlier port, which stays
open for 15 minutes. A listener of the gateway cannot take the earlier port
in the same deployment, which would fail: deploy the port change first, and
the listener once no connection uses the earlier port any more. If the
processor dies, requests wait about half a second for the next one, and only
those it was handling are lost to it.

Leave `responseBody = false` for LLM token streams and long-lived MCP responses
so buffering does not delay delivery. On agentgateway 1.7.0, buffering a
response can also drop its trailers. Set `requestBody = false` when a
detection-only route needs HTTP/1.1 request trailers. Blocking mode preserves
request trailers with full buffering.

Response buffering and size limits apply to every MIME type when enabled.
Coraza inspects plain text, HTML, XML, JSON (including `application/problem+json`)
and event streams by default. To change these types, supply the complete list
in `SecResponseBodyMimeType`. To match plaintext in a compressed body,
configure the gateway to decompress it before inspection.

### Deploy changes and read logs

Adding the first policy or removing the last restarts the gateway. A change
of the processor's package, port or unit, and rule edits, use the gateway's
normal reload. IDR validates rules before activation. In-flight requests keep their
original policy.

The processor listens on loopback in the gateway's network namespace,
on port `1023` by default. Give gateways sharing a namespace distinct
`idr.coraza.port` values.
[Service port conventions](../../docs/ports.md).

On the gateway host, read the processor's journal for rule matches and failures.
A processor that died shows there as `Coraza processor died`, not as a
restart of the unit, and raises the alert `IdrCorazaProcessorDied`. At a
processor change, systemd's `Found left-over process` warnings are expected.
For the `llm-gateway` service, run

```sh
journalctl -u llm-gateway-coraza.service
```
