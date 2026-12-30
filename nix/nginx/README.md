## Nginx

Import `modules.service.nginx` in a modular service. Each instance uses the
[service preset](../systemd/README.md#modular-service-preset) and listens on
no port until you set a listener. Give every HTTP server a `listen` of its
own. The service sets `daemon off` and puts its PID file under its own
runtime prefix, `/run/idr-nginx-<unit>/`.

This role serves files and proxies requests to a local application.

```nix
top: {...}: {
  system.services.web = {
    imports = [top.inputs.idr.modules.service.nginx];
    idr.nginx.settings = {
      worker_processes = "auto";
      events.worker_connections = 2048;
      http = {
        gzip = true;
        upstream.backend.server = {
          primary = "127.0.0.1:9000";
          backup = "127.0.0.1:9001 backup";
        };
        server.website = {
          listen = "127.0.0.1:8080";
          server_name = "example.com";
          root = ./public;
          location."/".try_files = "$uri $uri/ =404";
          location."/api/" = {
            proxy_pass = "http://backend";
            proxy_set_header = {
              host = "Host $host";
              client = "X-Real-IP $remote_addr";
            };
            add_header.cache = {
              priority = 200;
              value = "Cache-Control no-store";
            };
          };
        };
      };
    };
  };
}
```

To share an application's [network namespace](../network/README.md#place-a-service),
set `system.services.web.idr.network.join = "application"`. The loopback
addresses then reach that application's namespace. For an independent
[mesh workload](../mesh/README.md), set `idr.mesh.id` on `web` and give
its clients access through `idr.mesh.peers.<id>.inbound`. A gateway can
also [publish a listener](../network/README.md#publish-ports).

### Write and merge statements

Use [Nginx directive names](https://nginx.org/en/docs/dirindex.html). Write
the entire argument expression as one string, including any Nginx quotes.
Use `""` for a directive without arguments. Numbers render as numbers,
booleans as `on` or `off`, and Nix paths and packages as store paths.

- Write the top-level blocks `events`, `http`, `stream` and `mail` directly.
- Give each repeated statement a key. A scalar makes a directive and an
  attribute set makes a block, even when empty. In the example, `primary`
  identifies a `server` directive and `website` identifies a `server` block.
  Neither key appears in the file.
- For `location`, `upstream`, `map`, `geo`, `split_clients`, `if`, `limit_except`
  and `charset_map` blocks, the key supplies the block arguments. Set
  `_args` to give any block explicit arguments. Two locations can then
  have different keys and the same regular expression.
- A single directive such as `gzip = true` sets `gzip.default.value`.
  Use `value` to write an occurrence's arguments alongside its `priority`.
  Lower priorities come first across all siblings, including different
  directives and blocks. The default is 1000. Ties use lexical order by
  directive name and then occurrence key.
- To write a directive called `value`, `priority`, `_args`, `_type` or
  `sopsFile`, prefix it with an underscore. Prefix again to keep a literal
  underscore. For example, `_value` writes `value` and `__value` writes `_value`.

Another module can extend a single directive, change the order or remove a
statement. The following changes apply to the first example.

```nix
{lib, ...}: {
  system.services.web.idr.nginx.settings.http = {
    upstream.backend.server = {
      primary = lib.mkForce "127.0.0.1:9100";
      backup = lib.mkForce null;
    };
    server.website = {
      listen.ipv6 = "[::1]:8080";
      location."/api/" = {
        priority = 100;
        add_header.cache.priority = lib.mkForce 300;
        proxy_set_header.host = lib.mkForce null;
      };
      location."/".try_files = lib.mkForce null;
      location.images = {
        _args = "~* [.]png$";
        expires = "1h";
      };
    };
  };
}
```

Use `lib.mkMerge` and `lib.mkIf` at any level. Matching paths merge with the
usual Nix priorities. Put `lib.mkDefault` on the argument to let another
module override it independently of the statement's order. A winning `null`
removes the whole entry. Forcing an attribute set replaces everything under
that key, including defaults. The module sets `events.worker_connections`,
`error_log`, `http.access_log` and `http.include.mimeTypes`. Errors go to the
journal and access logging is off by default. When replacing `http` in full,
keep `access_log = false` or give Nginx a writable log file.

### Applications and gateways

An application can contribute part of a gateway's configuration. In this
role the application listens on `[::]:9000`. The application supplies a
route, and the gateway role chooses the listener and the clients it serves.

```nix
top: {config, ...}: {
  system.services.application = {
    imports = [
      top.self.modules.service.application
      top.inputs.idr.modules.service.nginx-gateways
    ];
    idr.mesh.id = "aaaaaaaaaaaa";
    idr.nginx.gateways.frontend = {
      mesh = {
        id = "bbbbbbbbbbbb";
        psk = {sopsFile = ./nginx-psk.enc.json; key = "psk"; generate.wireguard.psk = true;};
        upstreams.application.port = 9000;
      };
      settings.http.server.website.location."/api/".proxy_pass =
        "http://application";
    };
  };

  system.services.web = {
    imports = [
      config.system.services.application.idr.nginx.gateways.frontend.module
    ];
    idr.mesh.id = "bbbbbbbbbbbb";
    idr.mesh.peers."aaaaaaaaaaaa".inbound.http = {proto = "tcp"; port = 8080;};
    idr.nginx.settings.http.server.website = {
      listen = "[::]:8080";
      server_name = "example.com";
      root = ./public;
    };
  };
}
```

Each `module` imports Nginx. Several applications can contribute locations
to the same `server.website`. For another machine, take the application from
`top.self.nixosConfigurations.app-host.config.system.services.application`.
Omit `mesh` to contribute settings alone, for example when Nginx joins the
application's namespace and proxies to loopback.

With `mesh`, the gateway must have the given ID in the application's cluster.
Both machines read the PSK. Keep it in a separate SOPS file. Each upstream
opens its TCP port to the gateway and adds a server keyed by the application's
mesh ID under `http.upstream.<name>.server`. Nginx uses a shared `zone` and the
[namespace resolver](../network/README.md#resolve-names) to follow changes to
the backend addresses. The explicit `inbound` in the example lets the
application connect back to Nginx. Leave it out for one-way access.

### Monitoring HTTP traffic

Enable the [Prometheus exporter](https://github.com/nginx/nginx-prometheus-exporter)
on each Nginx service to monitor. Choose different ports for exporters
sharing a network namespace.

```nix
# In the web role
system.services.web.idr.nginx.exporter = {
  enable = true;
  port = 9113;
};
```

The exporter reads [stub_status](https://nginx.org/en/docs/http/ngx_http_stub_status_module.html)
over a private Unix socket and serves `/metrics` on `127.0.0.1` in the
service's namespace. Leave `http.server.idr-status` to the module. A
custom Nginx build needs the stub status and auth request modules.
Enabling or disabling the exporter changes the Nginx unit and restarts
it. Changing only the metrics port restarts the exporter.

The [collector](../telemetry/README.md) reads the `nginx` endpoint.
`nginx_http_requests_total` counts requests across the instance, including
the exporter's own status requests. Alerts cover failed status reads,
connections accepted but left unhandled, and slow or costly scrapes.

### Files, modules and deployments

Use a [runtime secret](../secrets/README.md#secrets-in-module-options) for a
file argument. For example, add TLS to the first server with a certificate
chain and a private key.

```nix
top: {config, lib, ...}: {
  idr.secrets.web-key = top.config.idr.secrets."tls-${(lib.importJSON ./meta.json).id}";
  idr.secrets.web-chain.chainOf = config.idr.secrets.web-key;
  system.services.web.idr.nginx.settings.http.server.website = {
    listen.tls = "127.0.0.1:8443 ssl";
    ssl_certificate = config.idr.secrets.web-chain;
    ssl_certificate_key = config.idr.secrets.web-key;
  };
}
```

Declare [`tls-<id>`](../idr/certs/README.md) in the role's
`flake-module.nix`. Nginx receives both runtime paths. For a source without `sopsFile`, put it in
the occurrence's `value`, for example `ssl_certificate_key.default.value`.
A secret contributed through a gateway needs a source that the gateway's
machine can provide. List gateway machines from other projects in the
SOPS source's `recipientMachines`.

The default package is `pkgs.nginx`. Select a package with additional
modules as follows. IDR loads the package's dynamic modules. Run upstream
applications such as PHP-FPM in their own services.

```nix
{pkgs, ...}: {
  system.services.web.idr.nginx = {
    package = pkgs.nginx.override {
      modules = pkgs.nginx.modules ++ [pkgs.nginxModules.brotli];
    };
    settings.http.brotli = true;
  };
}
```

IDR runs [`nginx -t`](https://nginx.org/en/docs/switches.html) at build time
where possible and again before every start and reload. For changes to
settings or the contents of a secret, the service signals the master to
[reload gracefully](https://nginx.org/en/docs/control.html) once the check
passes. In master mode the reload waits up to 30 seconds for a new
worker, so a port already in use fails the deployment. A failed check
leaves the running workers serving the previous
configuration. Changes to the package or the unit's access groups restart
the service.
