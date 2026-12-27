## GOST SOCKS5 adapter

Run [GOST](https://gost.run/en/) alongside an application that speaks SOCKS5.
It forwards each TCP connection through an HTTP CONNECT proxy. A refusal or
an unreachable proxy fails the connection. Have the application retry.

This role gives a worker an [Envoy forward proxy](../envoy/README.md#forward-proxy-for-runtime-destinations)
for a binary protocol on port 443. The worker accepts `ALL_PROXY` and uses
`socks5h` to pass hostnames through to the proxy.

```nix
top: {config, ...}: let
  worker = config.system.services.worker;
  adapter = config.system.services.worker-socks.idr.gost;
in {
  idr.secrets.egress-psk = {
    sopsFile = ./egress-psk.enc.json;
    key = "psk";
    generate.wireguard.psk = true;
  };
  system.services = {
    worker = {
      imports = [
        top.self.modules.service.worker
        top.inputs.idr.modules.service.envoy-gateways
      ];
      idr.mesh.id = "bbbbbbbbbbbb";
      idr.envoy.gateways.outbound = {
        id = "cccccccccccc";
        psk = top.idr-lib.secretSourceOf config.idr.secrets.egress-psk;
        egress.listeners = [];
        egress.forwardProxy = {
          hostnames = ["stream.example.com"];
          tls = false;
        };
      };
      systemd.service.after = ["worker-socks.service"];
      systemd.service.environment.ALL_PROXY = "socks5h://127.0.0.1:${toString adapter.port}";
    };
    worker-socks = {
      imports = [top.inputs.idr.modules.service.gost];
      idr.network.join = "worker";
      idr.gost.upstream = worker.idr.envoy.gateways.outbound.egress.forwardProxy.url;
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
{
  system.services.worker-socks.idr.gost = {
    upstream = "http://proxy.example.com:3128";
    connector.auth = {
      username = "worker";
      password = {sopsFile = ./proxy.enc.json; key = "password";};
    };
  };
}
```

A changed credential restarts GOST and closes its tunnels. Have the proxy
accept both credentials before switching the adapter, then retire the old
credential once all adapters have switched.
