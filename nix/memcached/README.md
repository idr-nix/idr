## Memcached

Use Memcached for data an application can fetch or compute again. All
clients of an instance can read, overwrite and evict each other's items.
Give separate applications or trust groups their own caches.

### A cache on the mesh

In the cache role, grant each application access to the TCP port.
The [mesh](../mesh/README.md) authenticates the clients and encrypts the
traffic. Keep each preshared key in its own SOPS file, accessible to
the cache and the client. The roles declare their services' mesh IDs in
their [metadata](../../docs/mk-role.md#role-metadata).

```nix
# nix/role/cache/flake-module.nix
idr.meta.roles.cache.cacheId = "ca0000000001";

# nix/role/shop/flake-module.nix
idr.meta.roles.shop.shopId = "aaaaaaaaaaaa";
```

```nix
# In the cache role on cache-1
system.services."cache-${meta.id}" = {
  imports = [top.inputs.idr.modules.service.memcached];
  idr.mesh.id = meta.cacheId;
  idr.memcached = {
    memoryMiB = 512;
    port = 11211;
    extraArgs = ["-I" "2m" "-c" "2048"];
    clients.shop = {
      meshId = top.self.idr.meta.roles.shop.shopId;
      psk = {sopsFile = ./shop-cache.enc.json; key = "psk"; generate.wireguard.psk = true;};
    };
  };
};

# In the shop role
system.services."shop-${meta.id}" = {config, ...}: let
  cache = top.self.nixosConfigurations.cache-1.config.system.services."cache-${top.self.idr.meta.roles.cache.id}";
in {
  imports = [cache.idr.memcached.clients.shop.module];
  idr.mesh.id = meta.shopId;
  systemd.service.environment.MEMCACHED_ADDRESS = config.idr.memcached-client.shop.address;
};
```

The application gets `<id>.mesh:11211` with the cache's mesh ID. Use the
client's `host` and `port` for software taking separate values. Use distinct
client names when one workload connects to several caches.

The example allows items up to 2 MiB and 2048 simultaneous connections.
Reserve memory for connections and other overhead in addition to the
item budget. Pass native flags as separate arguments in `extraArgs`.
For a file containing a secret, pass a [secret reference](../secrets/README.md#secrets-in-module-options)
in place of the file name. A change to the server arguments or one of
these files restarts the cache.

To add capacity, enable the same role on another machine. Use a client
that periodically resolves all the mesh addresses and distributes keys
across those servers. Otherwise use separate mesh IDs and give the
client the individual addresses. The servers do not replicate entries.
To replace or retire a server, allow for extra load on the backing store as
clients refill missing entries. There is no state to preserve.

See the [Mimir](../mimir/README.md#cache-repeated-queries),
[Loki](../loki/README.md#share-cached-chunks-and-query-results) and
[Tempo](../tempo/README.md#cache-block-lookups) examples.

### A local cache

For trusted applications on one machine, use a
[private namespace](../network/README.md#place-a-service).
Each cache in the same namespace needs its own TCP and exporter ports.

```nix
# In the shop role, in place of the service above
idr.network.namespaces."shop-${meta.id}" = {};
system.services = {
  "cache-${meta.id}" = {
    imports = [top.inputs.idr.modules.service.memcached];
    idr.network.join = "shop-${meta.id}";
    idr.memcached = {
      memoryMiB = 128;
      metrics.port = 9150;
    };
  };
  "shop-${meta.id}" = {
    idr.network.join = "shop-${meta.id}";
    systemd.service.environment.MEMCACHED_ADDRESS = "127.0.0.1:11211";
  };
};
```

With [monitoring](../../docs/monitoring.md), IDR runs the exporter on
loopback and alerts on failed scrapes, rejected connections and sustained
connection pressure. Set `metrics.enable = true` to run it without a
collector. The exporter reads statistics over the text protocol. Set
`metrics.enable = false` for binary-only or password-protected servers.
Compare hits and misses in `memcached_commands_total` with
evictions before increasing the item budget.
