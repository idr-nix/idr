## Jellyfin

[Jellyfin](https://jellyfin.org/) serves media to browsers and native clients.
For automatic takeover, enable the same role on two machines. A
[mesh singleton](../mesh/README.md#a-single-active-instance) runs one server
at a time. Both candidates see the same films at the same paths. Only the
active one mounts the image holding accounts, watch history and metadata.

### Shared state

Give Jellyfin a dedicated [Ceph RBD image](../ceph/README.md#clients)
with exclusive locking. Use a separate mesh ID for the storage client.
The cinema role declares both IDs in its
[metadata](../../docs/mk-role.md#role-metadata).
Each database commit waits for the image, so allow for storage latency
when importing a large library or migrating the database.
Here `cephxKey` is the [storage role's generator](../ceph/README.md#configure-the-cluster).

```nix
# nix/role/cinema/flake-module.nix
idr.meta.roles.cinema.cinemaId = "aaaaaaaaaaaa";
idr.meta.roles.cinema.storageId = "bbbbbbbbbbbb";
```

```nix
# In the storage role's ceph service
idr.ceph = {
  cluster.pools.cinema.application.rbd = {};
  cluster.rbd.cinema.images.server.size = "50G";
  clients.cinema = {
    meshId = top.self.idr.meta.roles.cinema.storageId;
    psk = {sopsFile = ./cinema.enc.json; key = "psk"; generate.wireguard.psk = true;};
    key = cephxKey ./cinema-cephx.enc.json;
    caps = {
      mon = "profile rbd";
      osd = "profile rbd pool=cinema";
    };
  };
};
```

### Server and ingress

Mount the films at `/srv/films` on each candidate before starting Jellyfin.
Give the `cinema-<role-id>` account read access. Reserve the same UID and
GID on each machine. The [Envoy ingress](../envoy/README.md#gateways) serves
`media.example.com` over HTTPS.

```nix
# In the cinema role
users.groups."cinema-${meta.id}".gid = 15105;
users.users."cinema-${meta.id}" = {isSystemUser = true; uid = 15105; group = "cinema-${meta.id}";};
system.services."cinema-${meta.id}" = let
  ceph = top.self.nixosConfigurations.storage1.config.system.services."ceph-${top.self.idr.meta.roles.storage.id}";
  films = "/srv/films";
in {
  imports = [top.inputs.idr.modules.service.jellyfin];
  idr.mesh.id = meta.cinemaId;
  services.storage = {
    imports = [ceph.idr.ceph.clients.cinema.module];
    idr.mesh.id = meta.storageId;
  };
  idr.envoy.gateways.public = {
    id = top.self.idr.meta.roles.ingress.ingressId;
    psk = {sopsFile = ./edge.enc.json; key = "psk"; generate.wireguard.psk = true;};
    ingress.tlsListeners = ["https"];
  };
  idr.jellyfin = {
    ha = {client = "cinema"; image = "cinema/server"; user = "cinema-${meta.id}";};
    admin = {
      name = "librarian";
      password = {
        sopsFile = ./cinema.enc.json;
        key = "password";
        generate.password.length = 48;
        rotate = null;
      };
    };
    media.films = {path = films; requiredMount = true;};
    libraries.Films = {collectionType = "movies"; paths = [films];};
    settings.system.ServerName = "Cinema";
    settings.network.PublishedServerUriBySubnet = ["all=https://media.example.com"];
    ingress.gateways = ["public"];
  };
};
```

```nix
# In the ingress service
imports = [
  top.self.nixosConfigurations.cinema1.config.system.services."cinema-${top.self.idr.meta.roles.cinema.id}".idr.envoy.gateways.public.module
];
```

Use the [ingress example's path handling](../envoy/README.md#example-an-ingress-for-a-public-status-page).
Normalize paths, merge slashes and reject or redirect escaped slashes
before routing. The ingress takes the public name from
`PublishedServerUriBySubnet` and forwards HTTP and WebSocket connections.
Leave `settings.network.LocalNetworkAddresses` empty so Jellyfin listens
on its mesh IPv6 address. For a subpath such as `/films`, append it to
the URL and set `settings.network.BaseUrl = "/films";`.
Jellyfin trusts forwarded headers from the declared gateways.
Keep query strings out of proxy logs because
[Jellyfin clients can send tokens in URLs](https://jellyfin.org/docs/general/post-install/networking/reverse-proxy/).

[Generate the credentials](../../docs/key-rotation.md#generated-secrets)
with `idr-rotate-keys --generated`, commit the encrypted files and deploy
the roles together. IDR completes the setup wizard over loopback before
serving clients. Open `https://media.example.com`, sign in as
`librarian` and grant each viewer an account with access to the
appropriate libraries.

Jellyfin keeps the administrator password in its database. IDR uses it
at each start to manage declared libraries. Keep `rotate = null`. Change
the password in Jellyfin, update the secret in SOPS and deploy it to
every candidate before the next restart. If a candidate starts with
the old password, it can still serve viewers but skips library updates.
Restart the service with the new password to apply them.

### Media and playback

Each `media` entry makes a host directory available at the same path,
read-only by default. Set `readOnly = false` and grant filesystem write
access only where Jellyfin should write files, such as downloaded
subtitles. New files are private by default. To share them with other
readers, grant the media group a default ACL on those directories.

Set `requiredMount` to the containing mount point or `true` when the
path itself is a mount. Keep the
[media storage](https://jellyfin.org/docs/general/administration/storage/)
available during scans. Jellyfin can remove missing items from its catalog.

Group paths of one media type in a [library](https://jellyfin.org/docs/general/server/libraries/).
For example, put a film at `/srv/films/Expedition (2026)/Expedition (2026).mkv`.
Supply local metadata or allow selected providers through an
[Envoy egress](../envoy/README.md#gateways).

At startup IDR adds missing libraries and paths and applies the native
`LibraryOptions` fields in each library's `options`. Omitted libraries
and paths stay in Jellyfin. To retire one, remove it from the role,
deploy all candidates and remove it in Jellyfin. Keep the corresponding
media mount until the library no longer uses it.

Use Jellyfin's XML element names under `settings.system`, `settings.network`
and `settings.encoding`. Each start applies the declared fields and keeps
other settings made through the dashboard. Use
[secret references](../secrets/README.md#secrets-in-module-options) for
passwords and keys. Protect state backups as secrets.

The cache and temporary transcodes are local to each machine. Leave at
least 2 GiB free on both the state and cache filesystems at startup,
plus space for concurrent transcodes. For
[hardware acceleration](https://jellyfin.org/docs/general/post-install/transcoding/hardware-acceleration/),
grant the service access to a [render device](../pci/README.md#native-drivers)
on every candidate and select the matching transcoder in Jellyfin.
Pass server flags in `extraArgs`. To change the bundled FFmpeg or web
client, override `package`.

### One server without the mesh

Use a [private namespace](../network/README.md#place-a-service) shared
with a trusted local client or proxy. Here `/persist` is a mounted filesystem.

```nix
# In the cinema role, in place of the service above
idr.network.namespaces."cinema-${meta.id}" = {};
system.services."cinema-${meta.id}" = {
  imports = [top.inputs.idr.modules.service.jellyfin];
  idr.network.join = "cinema-${meta.id}";
  idr.dataDirs.default = {path = "/persist/cinema-${meta.id}"; requiredMount = "/persist";};
  idr.jellyfin = {
    admin = {
      name = "librarian";
      password = {sopsFile = ./cinema.enc.json; key = "password"; generate.password.length = 48; rotate = null;};
    };
    media.films = {path = "/srv/films"; requiredMount = true;};
  };
};
```

Connect to `http://127.0.0.1:8096` within the namespace and add the films
in the dashboard. Use `idr.jellyfin.port` for another HTTP port.
For a single server on the mesh, combine the cinema role's mesh and
gateway settings with this
[data directory](../systemd/README.md#data-directories-of-modular-services)
and omit `ha` and `services.storage`. A single server uses a dynamic
user. To read group-owned media, add the group to
`systemd.service.serviceConfig.SupplementaryGroups` in the service.

### Operation

With [monitoring](../../docs/monitoring.md), watch for HTTP errors, slow
library requests, high server CPU use and repeated FFmpeg failures.
`settings.system.EnableMetrics = false;` turns off the Prometheus endpoint.
The FFmpeg alert uses the journal.

[Rotate the mesh PSKs](../../docs/mesh-operations.md#rotate-a-psk)
with `idr-rotate-keys --generated`. Replacing the
[Ceph client key](../ceph/README.md#rotate-keys) remounts the image and
interrupts playback.

Add or replace a candidate by enabling the same role with access to the
existing image and media. To retire one, run
`systemctl stop idr-mesh-netns@cinema-<role-id>.service` there and confirm
`systemctl is-active idr-mesh-active@cinema-<role-id>.target` on its
replacement before disabling the role. Playback can stop during takeover.
Reconnect at the same address.

To move the local server above to the shared image, stop Jellyfin and copy
the entire contents of `/persist/cinema-<role-id>/data/` into `data/` on the
image. Include `config/`, `data/`, `metadata/` and `plugins/`. Verify that
`data/config/system.xml` is present on the image and give the
`cinema-<role-id>` account ownership of the copied tree. Unmount the image
before starting either candidate.

Before an upgrade, stop all candidates and
[back up Jellyfin](https://jellyfin.org/docs/general/administration/backup-and-restore/).
Preserve `data/` on the image or `/persist/cinema-<role-id>/data` on the
single server. Back up the media separately.
For long migrations increase `idr.mesh.singleton.healthTimeoutSeconds`
and `systemd.service.serviceConfig.TimeoutStartSec` to allow for mounting,
startup and migration. Start one upgraded server, verify login and
playback, then upgrade and start the other candidates. Keep older
versions off the migrated image. To roll back, restore the matching
data before running the older version.
