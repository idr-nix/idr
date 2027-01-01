## ClamAV

[ClamAV](https://docs.clamav.net/) scans uploads, mail and other content.
The application sends bytes to `clamd` and decides what to do with the result.

### Two active scanners

Enable the same role on two machines with separate
[persistent directories](../systemd/README.md#data-directories-of-modular-services).
Each scanner starts from a local copy of the signatures. The roles declare
their services' mesh IDs in their [metadata](../../docs/mk-role.md#role-metadata).

```nix
# nix/role/antivirus/flake-module.nix
idr.meta.roles.antivirus.antivirusId = "222222222222";

# nix/role/uploads/flake-module.nix
idr.meta.roles.uploads.uploadsId = "333333333333";
```

```nix
# In the antivirus role on machines with /persist
system.services."antivirus-${meta.id}" = {
  imports = [top.inputs.idr.modules.service.clamav];
  idr.mesh = {
    id = meta.antivirusId;
    rolling.enable = true;
  };
  idr.dataDirs.default = {
    path = "/persist/antivirus-${meta.id}";
    requiredMount = "/persist";
  };
  idr.clamav = {
    feed.seed = top.inputs.clamav-seed.outPath;
    settings = {
      StreamMaxLength = "50M";
      MaxFileSize = "50M";
      MaxScanSize = "200M";
      AlertEncrypted = true;
    };
    clients.uploads = {
      meshId = top.self.idr.meta.roles.uploads.uploadsId;
      psk = {
        sopsFile = ./uploads.enc.json;
        key = "psk";
        generate.wireguard.psk = true;
      };
    };
  };
};
```

Use [`clamd.conf` settings](https://docs.clamav.net/manual/Usage/Configuration.html#clamdconf)
under `settings`. The stream and individual file limits here are 50 MiB.
The 200 MiB scan budget includes expanded content. ClamAV reports content
beyond a limit as detected, and here encrypted content too, so that the
application can withhold them. Leave room in the machine's `/tmp` for
`StreamMaxLength` per pending request and `MaxScanSize` per running scan,
of which there are up to `MaxThreads`, 10 by default.

### Signatures and updates

Before the first deployment, prepare a recent seed with
[FreshClam](https://docs.clamav.net/manual/Usage/SignatureManagement.html).
Run it against an empty directory with `DatabaseMirror database.clamav.net`
and `ScriptedUpdates no` in `freshclam.conf`. Archive `main.cvd`, `daily.cvd`,
`bytecode.cvd` and any matching `.sign` files under one directory. Publish the
archive as a project artifact and pin it as a flake input.

```nix
# In flake.nix
inputs.clamav-seed = {
  url = "tarball+https://artifacts.example.com/clamav-seed.tar.gz";
  flake = false;
};
```

For offline scanners, publish a new seed regularly, run
`nix flake update clamav-seed` and deploy. The seed installs only missing
or newer databases. For local signatures, set
`idr.clamav.feed.databases."company.ndb" = ./company.ndb;` in the service.
Use a distinct filename per database. Removing an entry removes that
file on deployment. These files and the seed enter the Nix store.

To check for updates between deployments, import a client of a
[ClamAV signature mirror](../clamav-mirror/README.md#connect-the-scanners)
on the mesh. To reach an external [private mirror](https://docs.clamav.net/appendix/CvdPrivateMirror.html)
instead, use an existing [Envoy egress](../envoy/README.md#gateways) with
uplink DNS and a route to TCP port 443.

```nix
# In the antivirus service, alongside feed.seed
imports = [top.inputs.idr.modules.service.envoy-gateways];
idr.envoy.gateways.outbound = {
  id = top.self.idr.meta.roles.egress.egressId;
  psk = {sopsFile = ./mirror.enc.json; key = "psk"; generate.wireguard.psk = true;};
  egress.hosts = ["mirror.example.com:443"];
};
idr.clamav.feed = {
  interval = "4h";
  settings.PrivateMirror = "https://mirror.example.com";
};
```

```nix
# In the egress service
imports = [
  top.self.nixosConfigurations.av1.config.system.services."antivirus-${top.self.idr.meta.roles.antivirus.id}".idr.envoy.gateways.outbound.module
];
```

Use [`freshclam.conf` settings](https://docs.clamav.net/manual/Usage/Configuration.html#freshclamconf)
under `feed.settings`. For the official mirror use `settings = {};`
inside `feed`, grant the egress `database.clamav.net:443` and provide
a [resolver](../pdns-recursor/README.md#dns-for-mesh-workloads) for the
public TXT record at `current.cvd.clamav.net`. Omit `feed.settings` to
disable downloads.

Give both `feed.clientCertificate` and a
[secret](../secrets/README.md#secrets-in-module-options) for `feed.clientKey`
if the mirror requires a client certificate. Let the mirror accept both
certificates until all scanners have fetched updates with the new one.

### Applications

Import the client module from one scanner. Here the upload service reads
a host and port from its environment. Use a different client name for
each ClamAV service you import in one application.

```nix
# In the uploads role
system.services."uploads-${meta.id}" = {config, ...}: let
  antivirus = top.self.nixosConfigurations.av1.config.system.services."antivirus-${top.self.idr.meta.roles.antivirus.id}";
  scanner = config.idr.clamav-client.uploads;
in {
  imports = [antivirus.idr.clamav.clients.uploads.module];
  idr.mesh.id = meta.uploadsId;
  # ... the upload process
  systemd.service.environment = {
    CLAMAV_HOST = scanner.host;
    CLAMAV_PORT = toString scanner.port;
  };
};
```

[Generate the PSKs](../../docs/key-rotation.md#generated-secrets) with
`idr-rotate-keys --initialize`, commit the encrypted files and deploy.
Keep a separate file for each client. `idr-rotate-keys --generated` and
a deployment rotate due PSKs through the [mesh](../../docs/mesh-operations.md#rotate-a-psk).

Use [`INSTREAM`](https://docs.clamav.net/manual/Usage/ClamdProtocol.html#instream)
to send the exact version of the file awaiting release. The scanner needs
no access to the upload directory or bucket. Its TCP protocol has no
authentication of its own. Grant access only to trusted clients. The mesh
encrypts connections and resolves `<id>.mesh`, with the scanners' ID, to
ready scanners on TCP port 3310 by default.

Release only that version after an `OK` reply. Block detected content.
Keep a file pending on a timeout, error or incomplete scan. If a connection
fails, resolve the name again and retry on another scanner.

### Rspamd

Give [Rspamd](../rspamd/README.md) its own grant. In this example its
[antivirus module](https://docs.rspamd.com/modules/antivirus/) sends
attachments separately. Rspamd recommends rejection for detections
and temporary rejection on scan failure. Configure the mail gateway to
honor these actions.

```nix
# In the antivirus service
idr.clamav.clients.scan = {
  meshId = top.self.idr.meta.roles.scan.scanId;
  psk = {sopsFile = ./scan.enc.json; key = "psk"; generate.wireguard.psk = true;};
};

# In the scan service, written as {config, ...}: { ... }
imports = [
  top.self.nixosConfigurations.av1.config.system.services."antivirus-${top.self.idr.meta.roles.antivirus.id}".idr.clamav.clients.scan.module
];
idr.rspamd.local = {
  "antivirus.conf".clamav = let
    scanner = config.idr.clamav-client.scan;
  in {
    type = "clamav";
    symbol = "CLAM_VIRUS";
    action = "reject";
    servers = "${scanner.host}:${toString scanner.port}";
  };
  "force_actions.conf".rules.SCAN_FAILED = {
    expression = "CLAM_VIRUS_FAIL";
    action = "soft reject";
    honor_action = ["reject"];
  };
};
```

### Local socket

Without a mesh ID the scanner listens only on its Unix socket. To
retain an ID while running locally, set `idr.mesh.enable = false;`.
Share the socket with a trusted process through a
[private group](../private-groups/README.md).

```nix
# In the uploads role with /persist, in place of its service above. Here config
# is the machine's.
idr.privateGroups = [{name = "scan-clients-${meta.id}"; owner = "local antivirus";}];
system.services."antivirus-${meta.id}" = {
  imports = [top.inputs.idr.modules.service.clamav];
  idr.dataDirs.default = {path = "/persist/antivirus-${meta.id}"; requiredMount = "/persist";};
  idr.clamav = {
    feed.seed = top.inputs.clamav-seed.outPath;
    settings.LocalSocketGroup = "scan-clients-${meta.id}";
  };
};
system.services."uploads-${meta.id}" = {
  # ... the upload process
  systemd.service = {
    serviceConfig.SupplementaryGroups = ["scan-clients-${meta.id}"];
    environment.CLAMAV_SOCKET = config.system.services."antivirus-${meta.id}".idr.clamav.socket;
  };
};
```

### Operation

Enable the same role on another VM to add capacity. Before retiring an
instance, verify the others have current signatures and enough capacity
to carry its load. Keep its data directory to preserve its signature
databases and mesh name on a replacement.

The scanner loads changed databases without restarting. Leave `SelfCheck`
enabled to pick up missed updates. Allow memory for both the loaded and
incoming databases during a reload. Changes to `clamd.conf` restart
replicas [by turns](../mesh/README.md#health-checks-and-rolling-restarts).

With [monitoring](../../docs/monitoring.md), check
`idr_clamav_database_version` for the version actually loaded on each
scanner and `idr_clamav_feed_runs_total` for the results of its update
checks. Alerts cover availability, saturation, failed reloads, missed or
slow update checks and official signatures older than seven days.
