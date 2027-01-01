## niks3 binary caches

[niks3](https://github.com/Mic92/niks3) is a Nix binary cache that keeps
its files in an S3 bucket and its index in PostgreSQL. Run replicas on
the [mesh](../mesh/README.md) or a single cache in a private namespace.

Import `modules.service.niks3` into a modular service. Write the flags of
`niks3-server`, as its `--help` and niks3's documentation describe them, under
`idr.niks3.settings`. The server listens on port 5751 of its namespace.

### A cache

The `cache` role serves `cache.example.com` through an
[Envoy ingress](../envoy/README.md#gateways), and reaches its database and its
bucket as mesh peers. Give it an empty PostgreSQL database that its user owns,
and a bucket. The role declares its service's mesh ID in its
[metadata](../../docs/mk-role.md#role-metadata).

```nix
# nix/role/cache/flake-module.nix
idr.meta.roles.cache.cacheId = "aaaaaaaaaaaa";
```

```nix
# nix/role/cache/nixos-module.nix
top: {config, lib, ...}: let
  meta = top.self.idr.meta.roles.cache;
  cfg = config.idr.roles.${meta.name};
  inherit (top.self.idr.meta.roles) ingress postgres objects;
in {
  key = toString ./nixos-module.nix;
  options.idr.roles.${meta.name}.enable = lib.mkEnableOption "the binary cache";

  config = lib.mkIf cfg.enable {
    system.services."cache-${meta.id}" = {
      imports = [top.inputs.idr.modules.service.niks3];
      idr.mesh.id = meta.cacheId;
      idr.mesh.rolling.enable = true;
      idr.mesh.peers.${postgres.postgresId} = {
        psk = {sopsFile = ./postgres-psk.enc.json; key = "psk"; generate.wireguard.psk = true;};
        names = ["postgres.internal.example.com"];
      };
      idr.mesh.peers.${objects.objectsId} = {
        psk = {sopsFile = ./objects-psk.enc.json; key = "psk"; generate.wireguard.psk = true;};
        names = ["objects.internal.example.com"];
      };
      idr.envoy.gateways.public = {
        id = ingress.ingressId;
        psk = {sopsFile = ./ingress-psk.enc.json; key = "psk"; generate.wireguard.psk = true;};
      };

      idr.niks3 = {
        ingress.gateways = ["public"];
        # Everyone who reaches the cache reads it.
        public = true;
        databasePassword = {sopsFile = ./cache.enc.json; key = "database-password";};
        signingKeys.cache = {
          sopsFile = ./signing.enc.json;
          key = "signer";
          generate.nixSigningKey.name = "cache.example.com";
        };
        settings = {
          server-url = "https://cache.example.com";
          cache-url = "https://cache.example.com";
          enable-read-proxy = true;
          db = "postgresql://cache@postgres.internal.example.com/cache?sslmode=verify-full";
          s3-endpoint = "objects.internal.example.com:443";
          s3-public-url = "https://objects.example.com";
          s3-bucket = "cache";
          s3-access-key = "cache";
          s3-secret-key-path = {sopsFile = ./cache.enc.json; key = "s3-secret";};
          api-token-path = {sopsFile = ./cache.enc.json; key = "api-token"; generate.random = {}; rotate = null;};
        };
      };
    };
  };
}
```

Set `idr.roles.${top.self.idr.meta.roles.cache.name}.enable = true;` on each
cache machine, such as `cache-1` and `cache-2`.
The ingress role imports
`top.self.nixosConfigurations.cache-1.config.system.services."cache-${top.self.idr.meta.roles.cache.id}".idr.envoy.gateways.public.module`.

The development shell generates a named Nix signing key and prepares
its successor in `signing.enc.json`. Give only the cache machines and
signing operators access to this file. Deploy the [reader configuration](#read-the-cache)
before the first rotation. To keep a manually supplied signing key, use
`signingKeys."cache.example.com-1"` and store just the base64 part of the
private key in its secret. List the corresponding public key in
`idr.niks3.client.publicKeys`, with its name as printed by
`nix key convert-secret-to-public`. With `settings.sign-program`, the
reader already gets `settings.sign-public-key`.

Keep the PSKs in separate files so the peer machines receive only
their own PSKs. The cache machines use `cache.enc.json` for the following.

| Key | Value |
|---|---|
| `database-password` | The password of the database user `cache` |
| `s3-secret` | The secret key of the S3 access key |
| `api-token` | Generated 64-character token with every permission |

### Settings

A setting is a flag, named without its leading dashes. A list repeats the
flag, and `null` leaves it out. A flag that names a file also takes a
[secret](../secrets/README.md#secrets-in-module-options), as above, or a Nix
path for a public file such as a CA. A changed secret restarts the server.

IDR sets `http-addr` from `idr.niks3.port`, and `oidc-config` when
`idr.niks3.oidc` names a provider.

Clients upload to S3 themselves, with URLs that the server signs for
`s3-public-url`: publishers must reach that address. With `enable-read-proxy`
the server also serves the files, so the bucket stays private. Without it,
set `cache-url` to the address that serves the bucket to Nix.

### The ingress

`idr.niks3.ingress.gateways` names the [gateways](../envoy/README.md#gateways)
that serve the cache under the host of `server-url`. Only they reach the
server's port. Through them, the server's health, readiness and metrics
endpoints answer 404, and so does `/api/cache-stats`, where niks3 shows the
cache's statistics without a token, unless `idr.niks3.ingress.publishStats`
is set.

### Monitoring

The [telemetry collector](../telemetry/README.md) scrapes `/metrics` on the
server's port inside its namespace. With `settings.tls-cert`, it uses HTTPS
and verifies the certificate against the host of `settings.server-url`.
For another DNS name or a private CA, set `serverName` or `caFile` under
`idr.telemetry.metrics.niks3.tcp.tls`.

With [deployment-managed rules](../mimir/README.md#rules-and-alerts),
Mimir checks each server and names the machine and service in the alert.
The wait starts when the condition holds over the rolling window.

| Alert | Default condition | Window | Wait |
|---|---|---|---|
| `IdrNiks3RequestsFailing` | At least five errors on a route and over 5% of its responses are errors | 10 min | 15 min |
| `IdrNiks3RequestsSlow` | Over 10% of requests to an interactive API route take longer than five seconds, with at least 20 requests | 15 min | 15 min |
| `IdrNiks3DatabasePoolExhausted` | All PostgreSQL connections in the pool are in use | Latest sample | 10 min |
| `IdrNiks3CommitsSlow` | Successful push commits average over 30 seconds, with at least three commits | 30 min | 10 min |
| `IdrNiks3GarbageCollectionFailed` | The server reports a new failed run | 1 hour | None |
| `IdrNiks3GarbageCollectionSlow` | Completed runs took over two hours on average | 1 hour | None |

Request errors include 5xx responses and S3 throttling (429). Probes,
scrapes and other 4xx responses such as cache misses do not count.
The latency rule excludes downloads and the scheduler's long-lived
connection. A failed GC count already present on the first scrape
does not trigger an alert.

Route all replicas' metrics to the same Mimir tenant. IDR labels their
telemetry with `idr_niks3_cache`, the cache's mesh ID. Two alerts cover
the whole cache, or each standalone server separately.

- `IdrNiks3UploadsStuck` fires when at least ten more uploads are pending
  than an hour ago and no replica has committed a push in the last hour.
  Both conditions must hold for two hours. One burst of abandoned uploads
  does not trigger it.
- `IdrNiks3GarbageCollectionOverdue` fires after roughly 36 hours of
  monitoring without a successful run on any replica. It applies to the
  `daily` schedule with up to six hours of randomized delay. A new cache
  gets the same grace period before its first run. The wait starts over
  if every replica stops reporting for more than five minutes.

With [Loki rules](../loki/README.md#rules-and-alerts),
`IdrNiks3InventoryRefreshFailing` warns when the number of inventory
refresh failures in the last ten minutes stays at five or more for
five minutes. The object and pending upload counts can then be out of date.

Leave `idr_niks3_cache`, `idr_niks3_gc`, `le`, `exported_result`,
`exported_route` and `exported_status` available when choosing telemetry labels.

Clients can deliberately skip paths above the size limit. For an
informational alert when this happens in the last hour, enable the rule
in the cache role.

```nix
# nix/role/cache/nixos-module.nix, in the cache service
idr.telemetry.alerts.idr-niks3.rules = {
  IdrNiks3UploadsSkipped.enable = true;
};
```

On [builders](#upload-what-a-machine-builds), route the journal source
`idr-niks3-upload` to Loki. Each alert names the machine and the upload
target's unit, `idr-niks3-upload-<target>.service`.

- `IdrNiks3UploadFailing` warns after 15 minutes of repeated failures to
  read or upload outputs. To allow for longer gaps between retries, Loki
  looks for a failure in the last ten minutes or in each of the last two
  25-minute windows. Separate failed uploads to the same target can
  trigger the alert even if a retry later succeeded.
- `IdrNiks3UploadQueueFailing` fires if the worker failed to start or
  could not read or update its queue in the last 30 minutes.
- `IdrNiks3UploadPathGone` fires if the worker dropped an output from
  the queue in the last hour because its store path had disappeared.

### Who may read and write

The API token has every permission. `idr.niks3.oidc` is niks3's OIDC
configuration file, with upstream's field names: each provider's rules grant
`read`, `write` or `admin` to the tokens whose claims match. A rule's
`bound_claims` names claims of the token, each with the values, or glob
patterns, of which one must match; a claim with a list, as `groups`, matches
when one of its values does.

The server fetches each issuer's keys. With `jwks_url`, the address of those
keys, it asks when a token arrives and starts without the issuer. It reaches
an issuer outside the mesh through an [egress](../envoy/README.md#gateways),
and one that its ingress serves, as `auth.example.com` below, through the
ingress:

```nix
# nix/role/cache/nixos-module.nix, in the cache service
idr.mesh.peers.${ingress.ingressId}.names = ["auth.example.com"];
```

In the ingress role, add
`idr.mesh.peers.${top.self.idr.meta.roles.cache.cacheId}.inbound.https = {proto = "tcp"; port = 443;};`
to the `ingress` service.

The read proxy serves everyone who reaches the cache until a rule grants
`read`. From then on it asks every reader for a token, which Nix sends as the
password of the cache's host in its
[netrc file](https://nix.dev/manual/nix/latest/command-ref/conf-file.html#conf-netrc-file),
and a token with any of the three permissions reads. `idr.niks3.public` says
which of the two is meant.

### Read the cache

Use `reader` to add the cache and its public keys to Nix. The reader needs
no access to the signing secrets.

```nix
# nix/role/workstation/nixos-module.nix
top: {lib, config, ...}: let
  meta = top.self.idr.meta.roles.workstation;
  cache = top.self.nixosConfigurations.cache-1.config.system.services."cache-${top.self.idr.meta.roles.cache.id}";
in {
  # ... role options
  config = lib.mkIf config.idr.roles.${meta.name}.enable {
    nix.settings = cache.idr.niks3.reader // {
      # For a cache that asks its readers for a token.
      netrc-file = "/home/alice/.config/nix/netrc";
    };
  };
}
```

`idr.niks3.client` gives [farm nodes](../nix-grpc-store/README.md#build-farm)
the API address `url` from `server-url`, the substitution address `cacheUrl`
from `cache-url` and the signing keys `publicKeys`. With the read proxy
enabled, `cacheUrl` defaults to `url`. Use public URLs without credentials
or query strings. Each client provides its own credentials.

With [`idr-rotate-keys --generated`](../../docs/key-rotation.md#generated-secrets)
the prepared key becomes current. Deploy the cache and its readers in
either order. `publicKeys` includes the current and prepared keys and
keeps earlier keys for previously signed paths. Retire an old public key
only after its paths have been signed again or retired. A forced
replacement drops previous trust and prepares a new successor. Readers
can reject paths signed only by the discarded keys.

On a machine without NixOS, the same settings go into the `nix.conf` of the
Nix that downloads: the daemon's, on a multi-user installation.

### Log in to read

A developer gets the token by logging in at the OpenID Connect issuer with
[`idr-oidc-login`](../oidc-tokens/README.md#log-in-as-a-developer), in a
browser:

```sh
idr-oidc-login --issuer https://auth.example.com --client-id cache --scope groups --host cache.example.com
```

The command writes the issuer's ID token, as the password of the cache's
host, to `~/.config/nix/netrc`, or to the file that `--netrc-file` names.

The login lasts as long as the issuer makes the client's ID tokens; log in
again after that. The issuer has a public client with the command's redirect
URI, here in [Authelia](../authelia/README.md#openid-connect-and-agentgateway).
It puts the user's groups into the ID token, which the command asks for with
`--scope groups`, and makes the client's ID tokens last eight hours instead
of one:

```nix
# nix/role/auth/nixos-module.nix, in the auth service
idr.authelia.settings.identity_providers.oidc = {
  claims_policies.cache.id_token = ["groups"];
  lifespans.custom.cache.id_token = "8 hours";
  clients = [{
    client_id = "cache";
    public = true;
    claims_policy = "cache";
    lifespan = "cache";
    redirect_uris = ["http://127.0.0.1:18581/callback"];
    scopes = ["openid" "groups"];
    require_pkce = true;
    pkce_challenge_method = "S256";
    token_endpoint_auth_method = "none";
  }];
};
```

A NixOS machine keeps such a login itself, with
[a user's token](../oidc-tokens/README.md#a-users-token-on-a-machine) of the
client `cache`: the user confirms the machine once, and its netrc file has
the `$ID_TOKEN` of each renewal. The client then also has the scopes that
that guide shows, its refresh tokens a lifespan in
`lifespans.custom.cache.refresh_token` for as long as the machine may be off,
and, to keep the browser login, the `grant_types`
`["authorization_code" "urn:ietf:params:oauth:grant-type:device_code" "refresh_token"]`.

The cache, which is not `public`, takes the client's ID as the audience of its
tokens, and grants by group. With [LDAP](../ldap/README.md) behind Authelia,
these are the `groups` of the [team input](../../docs/team-input.md):

```nix
# nix/role/cache/nixos-module.nix, in the cache service
idr.niks3.oidc.providers.team = {
  issuer = "https://auth.example.com";
  jwks_url = "https://auth.example.com/jwks.json";
  audience = "cache";
  rules = [
    {bound_claims.groups = ["cache-readers"]; scopes = ["read"];}
    {bound_claims.groups = ["cache-writers"]; scopes = ["read" "write"];}
  ];
};
```

### Garbage collection

Garbage collection runs daily by default. The default age limits are
30 days for closures and six hours for failed uploads. Set
`idr.niks3.gc.enable = false;` in the cache role to disable it.
Use `gc.schedule` to change the time and `gc.settings` for the flags of
`niks3 gc`, such as `older-than = "168h"` for seven days.

Each replica has a timer. Only the ready replica holding the
[mesh lease](../mesh/README.md#workload-details) `gc` starts collection
against its local server. If it goes offline, another replica takes the
lease for future runs. To collect now, run
`systemctl start cache-<role-id>-gc.service` on the holder. Other replicas
skip the request.

### Several machines

The replicas share the mesh ID, the database, the bucket and the secrets. With
[rolling restarts](../mesh/README.md#health-checks-and-rolling-restarts),
which use the server's readiness, a deployment or a changed secret restarts
the machines' servers one at a time.

niks3 knows one API token. A deployment that changes it reaches the machines
one after another, and until it has reached them all, each server refuses the
token that the others have. Uploads that carry the token stay in their queue
until then.

### A standalone cache

Without a mesh ID, join a [private namespace](../network/README.md#place-a-service).
Here PostgreSQL serves the machine's Unix socket and S3 shares the namespace
with the cache and its clients.

```nix
# In the cache role, in place of the service above
idr.network.namespaces."local-cache-${meta.id}" = {};
system.services."cache-${meta.id}" = {
  imports = [top.inputs.idr.modules.service.niks3];
  idr.network.join = "local-cache-${meta.id}";
  idr.niks3 = {
    public = true;
    databasePassword = {sopsFile = ./cache.enc.json; key = "database-password";};
    signingKeys."local-cache-1" = {sopsFile = ./cache.enc.json; key = "signing-key";};
    settings = {
      server-url = "http://localhost:5751";
      cache-url = "http://localhost:5751";
      enable-read-proxy = true;
      db = "host=/run/postgresql dbname=cache user=cache sslmode=disable";
      s3-endpoint = "127.0.0.1:9000";
      s3-use-ssl = false;
      s3-bucket = "cache";
      s3-bucket-lookup = "path";
      s3-access-key = "cache";
      s3-secret-key-path = {sopsFile = ./cache.enc.json; key = "s3-secret";};
      api-token-path = {sopsFile = ./cache.enc.json; key = "api-token";};
    };
  };
};
```

The timer collects locally without a lease. If several such caches share
a database, enable collection on just one of them.

### Upload what a machine builds

Import `modules.nixos.niks3-upload` on a machine that builds. Its Nix daemon
then queues the outputs of every build, and a worker uploads them. Builds do
not wait for the uploads.

```nix
# nix/role/builder/nixos-module.nix
top: {config, lib, ...}: let
  meta = top.self.idr.meta.roles.builder;
  cfg = config.idr.roles.${meta.name};
  cache = top.self.nixosConfigurations.cache-1.config.system.services."cache-${top.self.idr.meta.roles.cache.id}";
in {
  key = toString ./nixos-module.nix;
  imports = with top.inputs.idr.modules.nixos; [niks3-upload oidc-tokens];
  options.idr.roles.${meta.name}.enable = lib.mkEnableOption "the builder role";

  config = lib.mkIf cfg.enable {
    # The machine is a client of its own at the issuer.
    idr.oidc-tokens."builder-${meta.id}" = {
      issuer = "https://auth.example.com";
      clientId = "builder";
      clientSecret = {sopsFile = ./builder.enc.json; key = "client-secret";};
      files.token.template = "$ACCESS_TOKEN";
    };
    idr.niks3-upload.targets."cache-${meta.id}" = {
      derivationPattern = "-project-[^/]+[.]drv$";
      settings = {
        server-url = cache.idr.niks3.client.url;
        auth-token-path = config.idr.oidc-tokens."builder-${meta.id}".files.token;
      };
    };
  };
}
```

A target uploads to one cache. Its `settings` are the flags of
`niks3-hook serve`, given as the server's are. `derivationPattern` selects builds by the path of their
derivation; without it, the target uploads every build. The module sets the
daemon's `post-build-hook`: list other hooks in `beforeHooks` and
`afterHooks`.

The builder uploads with a [token of its own](../oidc-tokens/README.md#a-machines-token),
which it gets from the issuer as the client `builder`, registered there as
that guide shows, with the audience `cache`. The worker reads the token's
file again while it runs. The cache grants the client `write` and nothing
more, beside the rules for its [readers](#log-in-to-read) if it has them.
That scope uploads, and also creates and moves pins:

```nix
# nix/role/cache/nixos-module.nix, in the cache service
idr.niks3.oidc.providers.team = {
  issuer = "https://auth.example.com";
  jwks_url = "https://auth.example.com/jwks.json";
  audience = "cache";
  rules = [{bound_claims.client_id = ["builder"]; scopes = ["write"];}];
};
```

`auth-token-path` also takes another secret: the cache's API token, with
which the builder could also delete from the cache.

The queue is in `/var/lib/private/idr-niks3-upload-<target>`, which the
module keeps over the [root reset](../preset/README.md#persistent-data) of
the default machine. It keeps the outputs that wait in it from the garbage
collector until they are uploaded.
