## Forgejo Runner cache

Run Forgejo Runner's standalone cache server to reuse dependencies
between [one-job workers](../forgejo-runner/README.md). The worker
provides the workflow with a temporary cache URL and proxies requests
to the server. A [cache](https://forgejo.org/docs/v17.0/user/actions/advanced-features/#cache)
may miss or expire. Use [artifacts](../forgejo/README.md#store-actions-artifacts-and-logs-in-s3)
for files a later job must receive.

### Connect a runner pool

Use a separate service, data directory and secret for each set of
mutually trusted repositories. Forgejo Runner looks up entries by
repository name, but every client of a server uses the same credential.
Host jobs can read it. Keep different Forgejo installations separate,
since repository names can coincide.

This cache serves the `acme/site` pool in the
[runner example](../forgejo-runner/README.md#run-trusted-workflows-locally).
The cache role declares its service's mesh ID in its
[metadata](../../docs/mk-role.md#role-metadata).

```nix
# nix/role/cache/flake-module.nix
idr.meta.roles.cache.siteCacheId = "caac00000001";
```

```nix
# In the cache role on cache1
system.services."site-cache-${meta.id}" = {
  imports = [top.inputs.idr.modules.service.forgejo-runner-cache];
  idr.mesh.id = meta.siteCacheId;
  idr.dataDirs.default.path = "/p1/site-cache-${meta.id}";
  idr.forgejo-runner-cache = {
    port = 8088;
    secret = {sopsFile = ./site-cache.enc.json; key = "secret"; generate.random.bytes = 32; rotate = null;};
    clients.builds = {
      meshId = top.self.idr.meta.roles.ci.buildsId;
      psk = {sopsFile = ./builds-psk.enc.json; key = "psk"; generate.wireguard.psk = true;};
    };
  };
};
```

Add this entry to the `imports` of the `builds` service in the CI role.
The example uses host steps and supplies the archive tools for
`actions/cache`. Use the same compression tools on all workers.

```nix
({config, options, ...}: let
  cache = top.self.nixosConfigurations.cache1.config.system.services."site-cache-${top.self.idr.meta.roles.cache.id}";
  client = config.idr.forgejo-runner-cache-client.builds;
in {
  imports = [cache.idr.forgejo-runner-cache.clients.builds.module];
  idr.forgejo-runner = {
    packages = options.idr.forgejo-runner.packages.default ++ [pkgs.gnutar pkgs.gzip pkgs.zstd];
    settings.cache = {
      enabled = true;
      external_server = client.url;
      inherit (client) secret;
      host = "127.0.0.1";
    };
  };
})
```

Take `pkgs` from the surrounding role. The runner's `cache.host` is the
proxy address the job uses. For a container, choose an address reachable
from the container. Leave `cache.proxy_port` at zero so concurrent jobs
each get a free port.

### Other placements

On the same machine, the cache can join the runner's mesh namespace.
Replace the cache's `idr.mesh.id` with
`idr.network.join = "builds-${top.self.idr.meta.roles.ci.id}";`
and its client grant with `clients.builds = {};`. Import the client
module from that machine for a loopback URL. If neither service owns
a namespace, have both join the same [private namespace](../network/README.md#place-a-service).
The server listens on all interfaces there.

With a [remote executor](../forgejo-runner/README.md#supply-an-executor),
grant the worker's mesh ID access. Import the grant in the service that
owns the worker network. When the dispatcher runs elsewhere, omit the
grant import on the dispatcher and give it the worker's cache settings
to stage with each job.

```nix
# In the CI role's builds service, for the worker role on builder1
idr.forgejo-runner.settings.cache = let
  worker = top.self.nixosConfigurations.builder1.config.system.services."worker-${top.self.idr.meta.roles.worker.id}";
  client = worker.idr.forgejo-runner-cache-client.builds;
in {
  enabled = true;
  host = "127.0.0.1";
  external_server = client.url;
  secret = top.idr-lib.secretSourceOf client.secret;
};
```

### Operation

Run one server per cache. Its index and archives live together in the
[service data directory](../systemd/README.md#data-directories-of-modular-services).
Use a dataset quota to bound disk usage. The server cleans up old entries
on startup and periodically during requests. To start fresh, stop the
service and clear both the index and archives.

The server accepts one secret at a time. To rotate without interrupting
jobs, keep both caches reachable during the switch.

1. Deploy a second service with its own directory and secret. Use a new
   mesh ID for a mesh service or a different port in a shared namespace.
   Give it a distinct client name such as `builds-next` and import both
   grants on every worker.
2. Once the workers can reach the new cache, switch each dispatcher's
   `external_server` and `secret` together to the new client. The new
   cache starts empty.
3. After all dispatchers have switched and no queued or running job
   needs the old cache, remove its grants, service and credential.

Set `package` to use a compatible Forgejo Runner build and `logLevel` to
adjust journal verbosity. With [monitoring](../../docs/monitoring.md),
repeated cache errors raise an alert.
