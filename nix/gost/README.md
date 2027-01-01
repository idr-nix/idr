## GOST SOCKS5 adapter

Run [GOST](https://gost.run/en/) alongside an application that speaks SOCKS5.
It forwards each TCP connection through an HTTP CONNECT proxy. A refusal or
an unreachable proxy fails the connection. Have the application retry.

This role gives a worker an [Envoy forward proxy](../envoy/README.md#forward-proxy-for-runtime-destinations)
for a binary protocol on port 443. The worker accepts `ALL_PROXY` and uses
`socks5h` to pass hostnames through to the proxy. The role declares the
worker's mesh ID in its [metadata](../../docs/mk-role.md#role-metadata).

```nix
# nix/role/worker/flake-module.nix
idr.meta.roles.worker.workerId = "bbbbbbbbbbbb";
```

```nix
# nix/role/worker/nixos-module.nix
top: {config, lib, ...}: let
  meta = top.self.idr.meta.roles.worker;
  cfg = config.idr.roles.${meta.name};
  worker = config.system.services."worker-${meta.id}";
  adapter = config.system.services."worker-socks-${meta.id}".idr.gost;
in {
  # ... generated role declarations

  config = lib.mkIf cfg.enable {
    system.services = {
      "worker-${meta.id}" = {
        imports = [
          top.self.modules.service.worker
          top.inputs.idr.modules.service.envoy-gateways
        ];
        idr.mesh.id = meta.workerId;
        idr.envoy.gateways.outbound = {
          id = top.self.idr.meta.roles.egress.egressId;
          psk = {sopsFile = ./egress-psk.enc.json; key = "psk"; generate.wireguard.psk = true;};
          egress.listeners = [];
          egress.forwardProxy = {
            hostnames = ["stream.example.com"];
            tls = false;
          };
        };
        systemd.service.after = ["worker-socks-${meta.id}.service"];
        systemd.service.environment.ALL_PROXY = "socks5h://127.0.0.1:${toString adapter.port}";
      };
      "worker-socks-${meta.id}" = {
        imports = [top.inputs.idr.modules.service.gost];
        idr.network.join = "worker-${meta.id}";
        idr.gost.upstream = worker.idr.envoy.gateways.outbound.egress.forwardProxy.url;
      };
    };
  };
}
```

On the gateway, enable `idr.forwardProxy` and import the worker's
`idr.envoy.gateways.outbound.module`. Set `tls = false` on the grant for
raw TCP. For a client that supplies IP addresses, `allowPublic = true`
permits all public destinations on the grant's ports.

With any HTTP proxy, give `idr.gost.upstream` its URL. The adapter and
application can share a [local namespace](../network/README.md#place-a-service)
by setting `idr.network.join` on both. Every process in that namespace can
reach the adapter. Give each adapter in it a distinct `port` and, when
collecting metrics, `metricsPort`.

For a proxy that requires Basic authentication, supply a
[runtime secret](../secrets/README.md#secrets-in-module-options).

```nix
# In the worker-socks service, in place of its upstream
idr.gost = {
  upstream = "http://proxy.example.com:3128";
  connector.auth = {
    username = "worker";
    password = {sopsFile = ./proxy.enc.json; key = "password";};
  };
};
```

A changed credential restarts GOST and closes its tunnels. Have the proxy
accept both credentials before switching the adapter, then retire the old
credential once all adapters have switched.

### Monitoring

With a [telemetry collector](../telemetry/README.md), the
[default alerts](../telemetry/README.md#alerts) name the machine and the
adapter, such as `worker-socks-<role-id>`. Each condition must hold for
15 minutes.

[Mimir](../mimir/README.md#rules-and-alerts) evaluates the `idr-gost` group.

| Alert | Condition |
|---|---|
| `IdrGostProxyUnreachable` | At least five failed TCP connections to the proxy in the last ten minutes, exceeding 10% of attempts |
| `IdrGostProxySlow` | At least five successful connections in the last ten minutes, averaging over a second to establish |
| `IdrGostFileDescriptorsHigh` | GOST uses over 85% of its file descriptor limit |

Connection time covers TCP setup up to the start of HTTP CONNECT. GOST
first reports the failure counter after a failure. The alert counts
increases from that first reading.

In [Loki](../loki/README.md#rules-and-alerts), the `idr-gost-logs` group
reports `IdrGostProxyAuthenticationFailing` for at least three HTTP 407
responses in the last ten minutes. Check `connector.auth` and the account
on the proxy. Denied destinations (HTTP 403) count as successful TCP
connections and do not trigger the authentication alert.
