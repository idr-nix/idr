## imgproxy

Serve [resized images](https://docs.imgproxy.net/3.31.x/usage/processing)
from private originals. The application signs a URL for each transformation.
The browser requests it from imgproxy through [Envoy](../envoy/README.md#gateways).

### Read from object storage

Give imgproxy read access to the originals in `photos/catalog/`. In the
[RustFS role](../rustfs/README.md#applications), add a client with its own
policy and rotating keys. The images role declares imgproxy's mesh ID in its
[metadata](../../docs/mk-role.md#role-metadata).

```nix
# nix/role/images/flake-module.nix
idr.meta.roles.images.imagesId = "1a1a1a1a1a1a";
```

```nix
# In the storage service
idr.rustfs = {
  buckets.photos = {};
  clients.images = {
    meshId = top.self.idr.meta.roles.images.imagesId;
    psk = {sopsFile = ./images.enc.json; key = "psk"; generate.wireguard.psk = true;};
    keys.images-a = {sopsFile = ./images.enc.json; key = "secret"; generate.random = {};};
    rotation.names = ["images-a" "images-b" "images-c"];
    policy = {
      Version = "2012-10-17";
      Statement = [{
        Effect = "Allow";
        Action = ["s3:GetObject"];
        Resource = ["arn:aws:s3:::photos/catalog/*"];
      }];
    };
  };
};
```

Import the client in the images role. Give each replica the same mesh ID,
peer keys and signing pairs. The existing ingress serves `img.example.com`
with a certificate on its `https` listener.

```nix
# In the images role
system.services."images-${meta.id}" = {config, ...}: let
  storage = top.self.nixosConfigurations.storage1.config.system.services."storage-${top.self.idr.meta.roles.storage.id}";
  s3 = config.idr.rustfs-client.images;
in {
  imports = [
    top.inputs.idr.modules.service.imgproxy
    storage.idr.rustfs.clients.images.module
  ];
  idr.mesh = {
    id = meta.imagesId;
    peers.${meta.imagesId}.psk = {sopsFile = ./replicas.enc.json; key = "psk"; generate.wireguard.psk = true;};
    rolling.enable = true;
  };
  idr.envoy.gateways.public = {
    id = top.self.idr.meta.roles.ingress.ingressId;
    psk = {sopsFile = ./ingress.enc.json; key = "psk"; generate.wireguard.psk = true;};
    ingress.tlsListeners = ["https"];
  };
  idr.imgproxy = {
    ingress = {gateways = ["public"]; domain = "img.example.com";};
    signingPairs.shop.rotation = {
      secret = {
        sopsFile = ./shop-signing.enc.json;
        key = "pair";
        generate.random.bytes = 64;
        rotate.interval = "90day";
      };
      maxUrlLifetime = 604800;
    };
    signers.catalog.pair = "shop";
    settings = {
      IMGPROXY_ALLOWED_SOURCES = ["s3://photos/catalog/"];
      IMGPROXY_USE_S3 = true;
      IMGPROXY_S3_ENDPOINT = s3.endpoint;
      IMGPROXY_S3_REGION = s3.region;
      AWS_ACCESS_KEY_ID = s3.accessKey;
      AWS_SECRET_ACCESS_KEY = s3.secretKey;
      IMGPROXY_WORKERS = 4;
      IMGPROXY_REQUESTS_QUEUE_SIZE = 32;
      IMGPROXY_MAX_SRC_RESOLUTION = 24;
    };
  };
};

# In the ingress service
imports = [
  top.self.nixosConfigurations.images1.config.system.services."images-${top.self.idr.meta.roles.images.id}".idr.envoy.gateways.public.module
];
```

Run [`idr-rotate-keys --initialize`](../../docs/key-rotation.md#generated-secrets)
and commit the encrypted files. Follow the
[RustFS rotation procedure](../rustfs/README.md#rotate-client-credentials)
for the S3 login. For [Ceph](../ceph/README.md#rados-gateways), import
the gateway's mesh peer module and supply its endpoint, region and a
read-only user's access key and secret key in the same settings.

Use [imgproxy's environment variables](https://docs.imgproxy.net/3.31.x/configuration/options)
in `settings`. Lists join with commas. Use
[secret references](../secrets/README.md#secrets-in-module-options) for
individual credentials. End each source prefix at a slash to limit it
to that bucket, directory or host. With ingress enabled, specify the final
source URL because imgproxy will refuse redirects. For external HTTPS
sources, grant the destinations through an [egress gateway](../envoy/README.md#gateways).

### Sign image URLs

Import the signer in the application that issues URLs. Keep its SOPS file
separate from storage credentials and pairs for other applications.
The grant adds no mesh peer. A signer can authorize requests for any
source the imgproxy instance allows.

```nix
# In the catalog role
system.services."catalog-${meta.id}" = {config, ...}: let
  images = top.self.nixosConfigurations.images1.config.system.services."images-${top.self.idr.meta.roles.images.id}";
  signer = config.idr.imgproxy-signer.catalog;
in {
  imports = [images.idr.imgproxy.signers.catalog.module];
  # The catalog reads these settings at startup.
  systemd.service.environment = {
    IMAGE_BASE_URL = signer.baseUrl;
    IMAGE_KEY_FILE = signer.key.path;
    IMAGE_SALT_FILE = signer.salt.path;
  };
};
```

Read both hex files at startup. IDR restarts the application when they
change. If it reads both files on reload, set
`idr.imgproxy-signer.catalog.onChange = "reload";` and provide
`systemd.service.serviceConfig.ExecReload`. The base URL includes
`IMGPROXY_PATH_PREFIX`. For another origin, set `signers.catalog.baseUrl`
on imgproxy to the full URL before the signature.

For a WebP image that fits within 320 × 240 pixels, encode
`s3://photos/catalog/shoe.jpg` as URL-safe Base64 without padding. Have
the application [sign this exact path](https://docs.imgproxy.net/3.31.x/usage/signing_url)
including its leading slash.

```text
/rs:fit:320:240:0/czM6Ly9waG90b3MvY2F0YWxvZy9zaG9lLmpwZw.webp
```

Return `<baseUrl>/<signature>` followed by that path.
Encoding the source this way keeps Envoy's slash normalization from
changing the signed bytes. Anyone with the URL can reuse it.
To expire a URL, include [`exp:<unix timestamp>`](https://docs.imgproxy.net/3.31.x/usage/processing#expires)
in the path before signing. `IMGPROXY_TTL` controls response caching.

### Rotate signing pairs

For the seven-day links above, limit the lifetime in the issuing
application to seven days. `maxUrlLifetime` tells IDR how long links
must keep working. It does not set their expiry.

Deploy the initial secrets to every replica before the first promotion.
Run [`idr-rotate-keys --generated`](../../docs/key-rotation.md#generated-secrets)
in the project's scheduled CI job and deploy the encrypted changes to
the issuers and imgproxy replicas in either order. Keep the same pair
name. The key and salt rotate together as one generated value. Every
replica already accepts the prepared pair. It keeps accepting the old
one for the URL lifetime plus 48 hours from promotion, then restarts
to retire it without another deployment.

For permanent links, use a fixed pair in place of `signingPairs.shop.rotation`.

```nix
# In the images service
idr.imgproxy.signingPairs.shop = let
  part = key: {
    sopsFile = ./shop-fixed.enc.json;
    inherit key;
    generate.random.bytes = 32;
    rotate = null;
  };
in {
  key = part "key";
  salt = part "salt";
};
```

To replace a fixed pair, add a second pair and deploy it everywhere.
Once all replicas accept it, change `signers.catalog.pair` and deploy
the issuer. Remove the old pair only when its links may stop working.
You can also supply native `IMGPROXY_KEY` and `IMGPROXY_SALT` lists
alongside named pairs. Keep their entries in matching order.

### Operation

Enable the same role on another machine to add capacity. imgproxy keeps
no local data to migrate. Keep two or more healthy replicas for
[rolling restarts](../mesh/README.md#health-checks-and-rolling-restarts)
when settings, secrets or the `package` change. With
[monitoring](../../docs/monitoring.md) enabled, the collector reads
metrics on loopback. The ingress keeps metrics and health checks private.

For trusted local clients, omit `idr.envoy.gateways`,
`idr.imgproxy.ingress` and `idr.mesh`. Put imgproxy and the clients in a
[private network namespace](../network/README.md#place-a-service)
with `idr.network.join`. Use a [local RustFS client](../rustfs/README.md#a-single-member)
or another source reachable there. Clients
reach `http://127.0.0.1:8080/` by default. Set `idr.imgproxy.port` to
choose another port.
