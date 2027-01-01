## nix-grpc-store

The nix-grpc-store modules expose Nix stores and builders over gRPC. A
store fronts one machine's nix-daemon behind an Envoy ingress. A store, a
builder and a scheduler each run nix-grpc-daemon, the server of
nix-grpc-store.

A build farm's nodes stand behind an Envoy gateway, such as that same
ingress. The gateway balances the nodes' builders. The farm shares outputs
through a niks3 cache, which also picks the farm's active scheduler.

| Module | Use |
|---|---|
| `modules.service.nix-grpc-store` | Store, builder and scheduler under `system.services.<name>`. |
| `modules.service.nix-grpc-store-farm` | What a farm adds to its gateway, which a node's `farm.module` imports. |
| `modules.nixos.nix-grpc-store` | Backing nix-daemons' settings, client plugin, profiles and operator commands. |

A role with a store, a farm's node or a client has
`top.inputs.idr.modules.nixos.nix-grpc-store` among its imports.

### A store behind an ingress

The ingress terminates TLS with the site's certificate. It reaches the
store's nix-grpc-daemon over the mesh. Callers present [tokens](#tokens) of
an OpenID Connect issuer. nix-grpc-daemon fetches the issuer's keys through
an [egress](../envoy/README.md#gateways). The role declares the store's mesh
ID in its [metadata](../../docs/mk-role.md#role-metadata).

```nix
# nix/role/builder/flake-module.nix
idr.meta.roles.builder.builderId = "b1b1b1b1b1b1";
```

```nix
# nix/role/builder/nixos-module.nix
config = lib.mkIf cfg.enable {
  system.services."builder-${meta.id}" = {
    imports = [top.inputs.idr.modules.service.nix-grpc-store];
    idr.mesh.id = meta.builderId;
    idr.envoy.gateways = {
      public = {
        id = top.self.idr.meta.roles.ingress.ingressId;
        psk = {sopsFile = ./ingress-psk.enc.json; key = "psk"; generate.wireguard.psk = true;};
      };
      outbound = {
        id = top.self.idr.meta.roles.egress.egressId;
        psk = {sopsFile = ./egress-psk.enc.json; key = "psk"; generate.wireguard.psk = true;};
      };
    };
    idr.nix-grpc-store = {
      ingress = {
        gateways = ["public"];
        domains = ["builder.example.com"];
      };
      egress = "outbound";
      oidc.providers.sso = {
        issuer = "https://auth.example.com";
        audience = "nix-builder";
        rules = [
          # People, with a second factor.
          {bound_claims = {groups = ["developers"]; amr = ["mfa"];}; scopes = ["write"];}
          # CI runners, by their clients at the issuer.
          {bound_claims.client_id = ["ci-*"]; scopes = ["write"];}
        ];
      };
    };
  };
};
```

The ingress role imports the `public` entry's module,
`top.self.nixosConfigurations.builder-1.config.system.services."builder-${top.self.idr.meta.roles.builder.id}".idr.envoy.gateways.public.module`.
The ingress role serves `builder.example.com` on its HTTPS listener. The
listener offers `h2` and picks its filter chains by server name, as the
Envoy guide's
[public listener](../envoy/README.md#example-an-ingress-for-a-public-status-page)
does. A client's address is `builder.example.com`.

The egress role imports the `outbound` entry's module. It connects to the
hosts that the store's settings name, here the issuer:

```nix
# nix/role/egress/nixos-module.nix
config = lib.mkIf cfg.enable {
  system.services."egress-${meta.id}" = {
    imports = [
      top.inputs.idr.modules.service.envoy
      top.self.nixosConfigurations.builder-1.config.system.services."builder-${top.self.idr.meta.roles.builder.id}".idr.envoy.gateways.outbound.module
    ];
    idr.mesh.id = meta.egressId;
    idr.network = {
      dns.upstream = "physical";
      links.physical.routes = top.idr-lib.uplinkRoutes {https = {proto = "tcp"; port = 443;};};
    };
  };
};
```

`egress` leaves out the hosts that a mesh peer serves under its `names`,
such as an issuer behind the ingress. If no host is left, do not set
`egress`.

Enable the store's role on one machine only. Each machine has a store of
its own, and the ingress would mix the stores. For more than one machine,
use a [build farm](#build-farm).

Configure the store's garbage collection in the machine's Nix, with
`nix.gc.automatic` or `min-free` and `max-free`. For a store behind a
[nix-daemon of its own](#nix-daemons), configure it in that nix-daemon's
settings.

### Tokens

`oidc` takes upstream's
[OIDC rules](https://github.com/Mic92/nix-grpc-store/blob/v1.0.0/README.md#oidc-bearer-tokens).
A rule gives scopes to the tokens that meet it. Each scope is a role:

| Scope | Role | Allows |
|---|---|---|
| `read` | `read-only` | querying and downloading paths, and reading build logs |
| `write` | `write` | also uploading signed or content-addressed paths, and building |
| `admin` | `trusted` | also uploading unsigned paths, repairs and the raw worker protocol |

A token has the highest role among the rules that it meets, in every
provider of its issuer and one of its audiences. Bind each privileged rule
to the callers that it is for.

nix-grpc-daemon checks a token when a call starts. A call in progress, such
as a build, outlives the token.

Every reader can download any path and read every build log of the store.
If projects must not see each other's paths, give each project machines of
its own and a cache of its own. A nix-daemon of its own is not enough:
every user of the machine can read its store.

A `trusted` caller decides what the store's later builds contain, as
upstream's
[access control](https://github.com/Mic92/nix-grpc-store/blob/v1.0.0/README.md#access-control)
describes. Treat the `trusted` role as infrastructure access.

niks3 reads the same format. But in niks3, `write` publishes any path under
the cache's key. Give niks3 an audience of its own.

### Client certificates

For a store that terminates TLS itself, omit `ingress.gateways` and
use [private certificates](../idr/certs/README.md#certificate-authorities).
Issue the store and CI runner credentials into separate files. Only the
issuer needs the CA key.

```nix
# In the builder role's flake-module.nix
top: {config, lib, ...}: let
  meta = top.self.idr.meta.roles.builder;
  issuer = config.idr.secrets."builder-ca-${meta.id}";
in {
  # ... generated metadata and module
  idr.secrets = {
    "builder-ca-${meta.id}" = {
      sopsFile = ./ca.enc.json;
      generate.ca.commonName = "Build service";
    };
    "builder-${meta.id}" = {
      sopsFile = ./builder.enc.json;
      generate.certificate = {
        inherit issuer;
        subjectAltNames.dns = ["builder.internal"];
      };
    };
    "runner-${meta.id}" = {
      sopsFile = ./runner.enc.json;
      generate.certificate = {
        inherit issuer;
        usages = ["client"];
        commonName = "ci-1";
      };
    };
  };
}
```

Assign roles by common name or SPIFFE ID. Each enabled rule needs a
distinct priority. The first match wins, starting with the lowest number.

```nix
# In the builder role's nixos-module.nix, in place of the service above
top: {config, lib, ...}: let
  meta = top.self.idr.meta.roles.builder;
  cfg = config.idr.roles.${meta.name};
  s = top.config.idr.secrets;
in {
  # ... generated role declarations

  config = lib.mkIf cfg.enable {
    system.services."builder-${meta.id}" = {
      imports = [top.inputs.idr.modules.service.nix-grpc-store];
      idr.mesh.id = meta.builderId;
      idr.nix-grpc-store = {
        tls = {
          certFile = s."builder-${meta.id}".certificate.cert;
          keyFile = s."builder-${meta.id}";
          clientCaFile = s."builder-ca-${meta.id}".certificate.caBundle;
        };
        accessRules = {
          ci = {priority = 10; cn = "ci-*"; role = "write";};
          readers = {priority = 20; cn = "*"; role = "read-only";};
        };
      };
    };
  };
}
```

Give the CI client the `runner-<role-id>` key and its `certificate.cert`
chain. Have it verify `builder.internal` with the same `caBundle`.
The bundle includes earlier authorities through the expiry of the
client and server certificates they issued.

Set `accessRules.ci.enable = false;` to give CI clients the reader role
too. With rules, unmatched callers are refused. An empty set gives every
verified client `write`, or `trusted` with `trustClients`.

### Clients

A client machine's nix-daemon sends its builds to the store, with a
[token of its own](../oidc-tokens/README.md#a-machines-token). The client
machine uses [transparent proxies](../network/README.md#proxy-individual-sockets)
to reach the store and the issuer through the ingress.

```nix
# nix/role/ci/flake-module.nix
idr.meta.roles.ci.hostId = "c1c1c1c1c1c1";

# nix/role/ci/nixos-module.nix, with top.inputs.idr.modules.nixos.oidc-tokens among its imports
config = lib.mkIf cfg.enable {
  system.services."host-${meta.id}".idr.mesh = {
    id = meta.hostId;
    peers.${top.self.idr.meta.roles.ingress.ingressId} = {
      psk = {sopsFile = ./ci-psk.enc.json; key = "psk"; generate.wireguard.psk = true;};
      names = ["builder.example.com" "auth.example.com"];
    };
  };
  idr.network.namespaces.root.links."host-${meta.id}".proxies =
    lib.genAttrs ["builder.example.com" "auth.example.com"] (host: {inherit host; port = 443;});
  idr.oidc-tokens."builder-${meta.id}" = {
    issuer = "https://auth.example.com";
    clientId = "ci-1";
    clientSecret = {sopsFile = ./secrets.enc.json; key = "oidc-client-secret";};
    files.token.template = "$ACCESS_TOKEN";
  };
  idr.nix-grpc-store.client = {
    enable = true;
    profiles."builder-${meta.id}" = {
      address = "builder.example.com";
      parameters.token-file = config.idr.oidc-tokens."builder-${meta.id}".files.token.path;
    };
    buildMachines."builder-${meta.id}" = {
      profile = "builder-${meta.id}";
      systems = ["x86_64-linux"];
      maxJobs = 16;
    };
  };
  # With write, the store does the building.
  nix.settings.max-jobs = 0;
};
```

The ingress role declares the `host` service as its peer, with the same PSK and
`inbound.https = {proto = "tcp"; port = 443;};`. The issuer signs the client's
access tokens and gives them the store's audience, as the
[token's guide](../oidc-tokens/README.md#a-machines-token) shows. The
store's rule for `ci-*` gives the client `write`. The build hook uploads
the inputs that the client machine built itself. From a writer, the store
takes only paths signed by a key that it trusts, or content-addressed
paths. So a client with `write` leaves the building
to the store.

A developer's machine outside the mesh uses the package
`nix-grpc-store-cli`, with Nix and the plugin, for Linux and aarch64-darwin.
Its `withProfiles` takes profiles as `idr.nix-grpc-store.client.profiles`
does, but with paths instead of runtime secrets. Here the profile has a
`login` for the developer's own token:

```nix
# flake.nix of a project
devShells.${system}.default = pkgs.mkShell {
  packages = [
    (inputs.idr.packages.${system}.nix-grpc-store-cli.withProfiles {
      builder = {
        address = "builder.example.com";
        login = {
          issuer = "https://auth.example.com";
          clientId = "nix-grpc-store";
          audience = "nix-builder";
          scopes = ["openid" "groups"];
        };
      };
    })
  ];
};
```

```console
$ nix-grpc-store login builder
$ nix-grpc-store build builder .#package
```

`login` runs [`idr-oidc-login`](../oidc-tokens/README.md#log-in-as-a-developer)
and keeps the access token for the profile. For `idr-oidc-login`, the
issuer has a public client, as that guide describes. If the issuer's access
tokens are not JWTs, set `login.token = "id"`. The ID token's audience is
the client's ID, and the store's provider names that audience.

`nix-grpc-store` runs Nix against a profile:

| Command | Does |
|---|---|
| `nix-grpc-store build builder <nix build arguments>` | evaluate here and build there (`write`). The outputs stay there. |
| `nix-grpc-store copy-from builder <paths>` | download paths (`read-only`) |
| `nix-grpc-store copy-to builder <paths>` | upload signed or content-addressed paths (`write`) |
| `nix-grpc-store nix builder <nix arguments>` | any Nix command with `--store` |
| `nix-grpc-store uri builder` | the store URI, which names only the files of credentials |
| `nix-grpc-store doctor builder` | which certificate and token the calls present, whether the server takes them, and what failed |

A profile's `parameters` are upstream's
[URI parameters](https://github.com/Mic92/nix-grpc-store/blob/v1.0.0/README.md#uri-parameters)
and those of every Nix store. After the server answers once, a client
retries for `restart-grace` seconds, 120 by default, while the ingress,
the scheduler or a builder restarts.

### Build farm

Enable the same farm-node role on two machines, for two builders and two
scheduler candidates of one mesh ID. The farm's gateway balances the builds
over the builders of the active scheduler. Provision a
[niks3 cache](../niks3/README.md) and its S3 storage first.

To add capacity, start another VM with the same configuration and fresh
state. Each worker uses its mesh instance name, generated on first start
and kept across reboots. Leave `workerName` unset in a shared role.

```nix
# nix/role/farm-node/flake-module.nix
idr.meta.roles.farm-node.farmNodeId = "f1f1f1f1f1f1";
idr.meta.roles.farm-node.farmBuildsId = "f2f2f2f2f2f2";

# nix/role/farm-node/nixos-module.nix, with the oidc-tokens module of top.inputs.idr.modules.nixos among its imports
config = lib.mkIf cfg.enable {
  system.services."farm-node-${meta.id}" = {config, ...}: let
    cache = top.self.nixosConfigurations.cache-1.config.system.services."cache-${top.self.idr.meta.roles.cache.id}";
  in {
    imports = with top.inputs.idr.modules.service; [nix-grpc-store oidc-tokens];
    idr.mesh.id = meta.farmNodeId;
    # The node's token for niks3's API: scheduling and publication.
    idr.oidc-tokens.niks3 = {
      issuer = "https://auth.example.com";
      clientId = "farm-node";
      clientSecret = {sopsFile = ./niks3.enc.json; key = "oidc-client-secret";};
      egress = "outbound";
      files.token.template = "$ACCESS_TOKEN";
    };
    idr.envoy.gateways = {
      # The farm's balancer over the mesh. It reaches the active
      # scheduler and the builder of each build. It serves
      # farm.example.com.
      public = {
        id = top.self.idr.meta.roles.ingress.ingressId;
        psk = {sopsFile = ./ingress-psk.enc.json; key = "psk"; generate.wireguard.psk = true;};
      };
      outbound = {
        id = top.self.idr.meta.roles.egress.egressId;
        psk = {sopsFile = ./egress-psk.enc.json; key = "psk"; generate.wireguard.psk = true;};
        # Where niks3 sends uploads.
        egress.hosts = ["objects.example.com:443"];
      };
    };
    idr.nix-grpc-store = {
      metricsListen = "127.0.0.1:9464";
      farm = {
        gateway = "public";
        name = "ci";
        domains = ["farm.example.com"];
      };
      egress = "outbound";
      oidc.providers.sso = {
        issuer = "https://auth.example.com";
        audience = "nix-builder";
        rules = [
          {bound_claims.groups = ["developers"]; scopes = ["write"];}
          {bound_claims.client_id = ["ci-*"]; scopes = ["write"];}
        ];
      };
      niks3 = cache.idr.niks3.client // {
        tokenFile = config.idr.oidc-tokens.niks3.files.token;
        # For reading a private cache.
        cacheCredentials.password = {sopsFile = ./niks3.enc.json; key = "cache-password";};
      };
      # The builds go to a nix-daemon of their own.
      backend.daemon = "farm-builds-${meta.id}";
    };
  };
  system.services."farm-builds-${meta.id}" = {
    imports = [top.inputs.idr.modules.service.nix-daemon];
    idr.mesh.id = meta.farmBuildsId;
    idr.envoy.gateways.outbound = {
      id = top.self.idr.meta.roles.egress.egressId;
      psk = {sopsFile = ./egress-psk.enc.json; key = "builds"; generate.wireguard.psk = true;};
      egress.forwardProxies.downloads.allowPublic = true;
    };
    idr.nix-daemon = {
      # A ZFS dataset of its own, or a directory that Impermanence keeps.
      root = "/srv/farm-builds-${meta.id}";
      # The cache goes through this gateway entry's static egress. The
      # downloads of fixed-output builds go through the grant.
      egress = "outbound";
      forwardProxy = "downloads";
      settings = {
        max-jobs = 8;
        system-features = ["kvm" "big-parallel"];
        min-free = 20 * 1024 * 1024 * 1024;
        max-free = 100 * 1024 * 1024 * 1024;
      };
    };
  };
};
```

The ingress role imports the `farm.module` of the node's service, from one
of the farm's machines, in place of the `public` entry's module. The
ingress role serves the farm's domains as it serves a store's domains. The
egress role imports the `outbound` entries' modules of both services and
enables `idr.forwardProxy`. A client's address is `farm.example.com`.

For a dedicated client listener, set `tls.mesh.enable = true` under
`idr.nix-grpc-store` on the nodes. For reverse tunnels, identify the
builders there with `farm.tunnel.names` or `farm.tunnel.spiffeId`.
In the ingress role, add ports and sources alongside the TLS settings.

```nix
# In the ingress service
idr.nix-grpc-store-farm.ci = {
  listeners.runners = {port = 50051; sources = ["192.0.2.0/24"];};
  tunnel = {port = 9443; nodesPort = 50053; sources = ["198.51.100.0/24"];};
};
```

A nonempty `sources` list publishes the client listener. Set `publish = false`
to keep it private. Its mesh `clients` retain access. Builders use
`tunnel.port` to receive builds and `tunnel.nodesPort` to reach the scheduler.
Both ports use `tunnel.sources`. Set either source list to
`top.idr-lib.allNetworks` to allow all IPv4 and IPv6 addresses.

The [cache declaration](../niks3/README.md#read-the-cache) supplies both
addresses and the public keys, including the prepared and earlier keys.
Each node supplies its own credentials. For an external cache, set `url`,
`cacheUrl` and `publicKeys` directly under `niks3`.

The farm reports a build as done after the cache takes its outputs. A rule
of the cache's
[OIDC configuration](../niks3/README.md#who-may-read-and-write) grants
`write` to the node's client at the issuer:
`{bound_claims.client_id = ["farm-node"]; scopes = ["write"];}`. The farm's
calls to niks3 need only `write`.

### A private store without the mesh

Join the store and its trusted client to the same
[private namespace](../network/README.md#place-a-service). Omit `idr.mesh.id`
or set `idr.mesh.enable = false` to keep an ID while running outside the mesh.

```nix
# In the builder role, in place of its mesh service above
config = lib.mkIf cfg.enable {
  idr.network.namespaces."builds-${meta.id}" = {};
  system.services."builder-${meta.id}" = {
    imports = [top.inputs.idr.modules.service.nix-grpc-store];
    idr.network.join = "builds-${meta.id}";
    idr.nix-grpc-store = {
      listen = "[::1]:50051";
      networkTrust = true;
    };
  };
  system.services."ci-${meta.id}".idr.network.join = "builds-${meta.id}";
};
```

The client uses `grpc://[::1]:50051?insecure=true`. With `networkTrust`,
every process in this namespace can write to the store. Use client
certificates or OIDC to distinguish callers. The farm gateway, automatic
ingress and egress, and mesh certificates require the mesh.

### nix-daemons

The nix-daemon behind a workload is the machine's own, unless
`backend.daemon` names a service of the same machine with
[`modules.service.nix-daemon`](../nix-daemon/README.md). The farm's node
above does this. That service's nix-daemon keeps a store of its own, under
its `root`. The workload's builds, imports and roots are in that store, and
not in the machine's `/nix/store`.

The workload becomes a client of that nix-daemon. With `niks3`, the
workload also points the nix-daemon at the farm's cache. A workload that
needs trust, as a builder does, makes that nix-daemon trust every client
that it has. Give such a workload a nix-daemon of its own. Other users join
that nix-daemon only if they may be trusted.

With IDR's preset the machine's nix-daemon runs in root. Configure
[proxies for the cache](#clients) and a
[forward proxy for downloads](../envoy/README.md#share-a-grant-with-local-programs).

### Operations

Run `nix-grpc-store-ops` as root on a machine with workloads:

| Command | Does |
|---|---|
| `status [unit]` | health, scheduler and the last drain. With `metricsListen`, also why it takes no builds (`low_disk`, `local_daemon`, `stopping`), builds in progress, failed publications and refusals. |
| `drain <unit>` | stops taking builds, finishes and publishes the builds that clients asked for, and stops. After `stopTimeout`, it cancels the builds that remain. |
| `restart <unit>` | a drain and a start, in the service's turn among its instances |
| `cutoff <unit>` | ends every call and build now, and starts again |
| `pin <unit> <name> <path>`, `unpin`, `roots` | durable roots of the store's paths |
| `export <unit> <dir>`, `import <unit> <dir>` | the pinned closures, their roots and the build logs, as a binary cache that `nix copy` reads |
| `preflight` | whether each workload's nix-daemon answers on its socket. It asks no server. |
| `retire <unit> --yes` | drain and stop. `--remove-roots` drops its roots. |

For a planned replacement of a farm node:

1. Deploy the new workload.
2. Check that the new workload serves.
3. Drain the old workload.
4. Remove the old workload's role.

A builder drains for up to `stopTimeout` seconds. The scheduler can give
the builds that the old workload did not finish to other builders. Builds
continue while the scheduler restarts or another candidate takes its
place.

If you know outputs at deployment, retain them through the machine's Nix
configuration or a profile. Use `pin` for paths that you select after a
build. Outputs published to niks3 follow the cache's retention policy.

The temporary roots of a client's session expire after the session is idle
for an hour. They expire sooner when nix-grpc-daemon restarts or loses its
connection to the nix-daemon. When a new session starts while it holds 256
sessions, the roots of the session that was idle longest expire.

`import` restores into the workload's store. To verify the export in a
separate store, copy the closures there. Then verify every path.

```console
# nix-grpc-store-ops export builder-<role-id> /var/backup/builder
# nix copy --no-check-sigs --from file:///var/backup/builder/cache --to /tmp/restore \
    $(jq -r '.roots[].target' /var/backup/builder/roots.json)
# nix store verify --store /tmp/restore --all --no-trust
# nix-grpc-store-ops import builder-<role-id> /var/backup/builder --no-check-sigs
```

`--no-trust` checks the paths' contents without their signatures. Paths
that the store built have no signatures, unless its nix-daemon or a farm's
cache signed them.

Upgrade the farm's niks3 first. A release of nix-grpc-store may need a newer
niks3. Deploy the farm's machines together, including its gateways. Their
instances restart in turn, and each builder restarts after its drain. A
changed `nix.conf`, of the machine or of the daemon's service, restarts the
nodes behind it in the same way.

The node's token for niks3 renews while the node runs. A deployment that
changes only the node's `clientSecret` or the cache's password restarts no
node. Instead, nix-grpc-daemon, its uploads and its nix-daemon read the
files again.

nix-grpc-daemon reads the `oidc` rules when it starts. So a deployment that
changes the rules restarts the service, as a
[rolling restart](../mesh/README.md#health-checks-and-rolling-restarts).
By default, a deployment waits for a scheduler-only node to restart.
Builders, including those that also schedule, restart in the background
after draining (`idr.mesh.rolling.wait = 0`). If a builder publishes a port
directly, the switch still waits for the replacement to serve that port.

Until an instance restarts, it applies the old rules even to new calls.
Under `rollout`, `idr-mesh status` shows whether the instance runs the
deployed definition.

To apply a change at once, as when you withdraw access, deploy the change.
Then run `cutoff` on every instance that applies the rules.

A node of a farm without `tls.mesh.enable` and without `oidc` gives
`trusted` to every call with a bearer token from the farm's domains. So
deploy `oidc`, without `networkTrust`, first. Add `farm.domains` in a later
deployment, once every node runs with `oidc`.

### Monitoring

Set `idr.nix-grpc-store.metricsListen = "127.0.0.1:9464";` on the service.
The [telemetry collector](../telemetry/README.md) scrapes `/metrics` every
15 seconds for an IP address or `localhost`. Remove `metricsTextfile` from
existing configurations. The `worker` label on `nix_grpc_build_info` is
the persistent mesh instance name, or the host name outside the mesh,
unless you set `workerName`.

With [deployment-managed rules](../mimir/README.md#rules-and-alerts),
these three alerts name the service and machine.

- `IdrNixGrpcBuilderUnavailable` fires when `nix_grpc_unavailable` reports
  low disk space (`low_disk`) or an unresponsive Nix daemon (`local_daemon`)
  for five minutes. A planned drain (`stopping`) does not trigger it.
- `IdrNixGrpcPublishFailed` fires when a builder reports a new failure
  to publish outputs to niks3 in the last 15 minutes. Failures already
  present on the first scrape do not count. When niks3 exhausts its
  retries, the client sees a failure even though the local build succeeded.
- `IdrNixGrpcBuildUnplaceable` fires after the active scheduler spends
  a minute with builds that no builder can take. It lists the requested
  system and features. A busy builder still counts as a match.

Leave `features` available for the scheduler so a build that needs no
extra features cannot pick up a label of your own. Leave `exported_kind`,
`exported_reason`, `exported_system` and `exported_features` for Alloy.

A node that loses the lead can report old `nix_grpc_sched` values until
its clients and builders leave. nix-grpc-store's
[farm dashboard](https://github.com/Mic92/nix-grpc-store/blob/v1.0.0/deploy/helm/nix-grpc-farm/files/farm.json)
takes the `max` of `queued` over the nodes. It reads `workers` and
`clients` only from the node whose `nix_grpc_sched{kind="leader"}` is 1.

Set `metricsListen` on every scheduler candidate as in the
[build farm](#build-farm) example and route their metrics to the same
Mimir tenant. IDR labels each monitored scheduler's telemetry with the
gateway's mesh ID and the farm name, `idr_nix_grpc_farm="<id>:ci"`
in the example. Farms with the same name on different gateways stay separate.

`IdrNixGrpcFarmSchedulerMissing` names the farm and gateway after five
minutes without a reported leader. A handover within that time stays
quiet. If a collector stops reporting, its last reading counts for up to
one minute before the five-minute wait begins.
