## LiveKit Egress

Run [Egress](https://docs.livekit.io/transport/self-hosting/egress/) to
record and stream [LiveKit](../livekit/README.md) rooms, participants,
tracks and web pages. Applications start jobs through the LiveKit API.
The workers take jobs from the same Redis service as the LiveKit servers.
The package enables `faac`, which Nixpkgs marks unfree and Egress
requires for AAC encoding. The exception applies only to this dependency.

### A worker

Declare a client for the recorder's mesh ID on each of LiveKit,
[Valkey](../valkey/README.md#replicas-and-failover) and
[RustFS](../rustfs/README.md#applications). Give the RustFS client write
access to the recordings bucket. Here the role uses Sentinel and runs
on several machines. It declares the recorder's mesh ID in its
[metadata](../../docs/mk-role.md#role-metadata).

```nix
# nix/role/recordings/flake-module.nix
idr.meta.roles.recordings.recorderId = "cccccccccccc";
```

```nix
# nix/role/recordings/nixos-module.nix
top: {config, lib, ...}: let
  meta = top.self.idr.meta.roles.recordings;
  cfg = config.idr.roles.${meta.name};
  media = top.self.nixosConfigurations.media-1.config.system.services."media-${top.self.idr.meta.roles.media.id}";
  database = top.self.nixosConfigurations.db1.config.system.services."database-${top.self.idr.meta.roles.database.id}";
  storage = top.self.nixosConfigurations.storage-1.config.system.services."storage-${top.self.idr.meta.roles.storage.id}";
in {
  key = toString ./nixos-module.nix;
  options.idr.roles.${meta.name}.enable = lib.mkEnableOption "recording workers";
  config = lib.mkIf cfg.enable {
    system.services."recorder-${meta.id}" = {config, ...}: let
      lk = config.idr.livekit-client.recorder;
      db = config.idr.valkey-client.recorder;
      s3 = config.idr.rustfs-client.recorder;
    in {
      imports = [
        top.inputs.idr.modules.service.livekit-egress
        media.idr.livekit.clients.recorder.module
        database.idr.valkey.clients.recorder.module
        storage.idr.rustfs.clients.recorder.module
      ];
      idr.mesh.id = meta.recorderId;
      idr.livekit-egress = {
        replicas = {
          enable = true;
          psk = {sopsFile = ./workers.enc.json; key = "psk"; generate.wireguard.psk = true;};
        };
        settings = {
          api_key = lk.apiKey;
          api_secret = lk.apiSecret;
          ws_url = lk.wsUrl;
          redis = {
            sentinel_master_name = db.sentinel.primaryName;
            sentinel_addresses = ["${db.host}:${toString db.sentinel.port}"];
            username = db.user;
            password = db.password;
          };
          storage.s3 = {
            endpoint = s3.endpoint;
            access_key = s3.accessKey;
            secret = s3.secretKey;
            region = s3.region;
            bucket = "recordings";
            force_path_style = true;
          };
        };
      };
    };
  };
}
```

Write [Egress settings](https://github.com/livekit/egress/blob/v1.16.0/README.md#config)
in their native form, including `cpu_cost` for admission and `session_limits`
for recording limits. Use [secrets](../secrets/README.md#secrets-in-module-options)
for passwords, storage credentials and API secrets. Leave `cluster_id` empty
for the self-hosted LiveKit server.

A room composite with `audio_only` and no layout or custom template uses
the SDK directly. Browser jobs use sandboxed Chromium and the worker's
own display and audio services. If you set `chrome_flags.enable-features`,
include `EnableIPv6ReachabilityOverride` for mesh DNS. To reach peers
outside the mesh, declare
[Envoy egress](../envoy/README.md#gateways) destinations for fixed
hosts or a restricted [forward proxy](../envoy/README.md#forward-proxy-for-runtime-destinations)
for proxy-aware clients. Grant access only to the destinations that
applications and their recording requests need.

For a single worker outside the mesh, omit `idr.mesh.id` and the client
imports. Here LiveKit and Redis already run in the same private
[network namespace](../network/README.md) as the recorder. With monitoring
enabled, give the recorder a different metrics port from LiveKit.

```nix
# In the studio role
idr.network.namespaces."studio-${meta.id}" = {};
system.services."recorder-${meta.id}" = {config, lib, ...}: {
  imports = [top.inputs.idr.modules.service.livekit-egress];
  idr.network.join = "studio-${meta.id}";
  idr.livekit-egress.settings = {
    api_key = "recorder";
    api_secret = {sopsFile = ./studio.enc.json; key = "recorder";};
    ws_url = "ws://127.0.0.1:7880";
    prometheus_port = lib.mkIf config.idr.telemetry.collecting 6791;
    redis = {
      address = "127.0.0.1:6379";
      password = {sopsFile = ./studio.enc.json; key = "redis";};
    };
  };
};
```

### Storage

Egress uploads a file when the recording finishes. Segmented outputs
upload completed segments as the job runs. Applications can supply
[output settings](https://docs.livekit.io/transport/media/ingress-egress/egress/outputs/)
per job. Give each job its own output path.

Use `backup` to redirect uploads after a storage failure. For local
files, set `storage.prefix` or `backup.prefix` to
`/var/lib/livekit-egress-<unit>/`. On a machine that resets its root at
boot, map `idr.dataDirs.default` to persistent storage to keep the
recordings. Each worker also needs scratch space for concurrent recordings
and pending uploads. Give it a dedicated volume with `idr.dataDirs.scratch`.
For example, add this to the
recorder above, with both [mounts](../systemd/README.md#data-directories-of-modular-services)
available on every worker.

```nix
# nix/role/recordings/nixos-module.nix, in the recorder service
idr.dataDirs = {
  default = {path = "/p1/recordings-${meta.id}"; requiredMount = true;};
  scratch = {path = "/p1/scratch-${meta.id}"; requiredMount = true;};
};
idr.livekit-egress.settings.backup.prefix = "/var/lib/livekit-egress-recorder-${meta.id}/";
```

### Operations

Add capacity by enabling the same role on another machine. Keep
enough spare capacity for the loss of a worker. A failed worker
interrupts its jobs. Uploaded objects survive. Applications can
start replacement jobs after checking the original jobs' status.
After a crash, check the interrupted job's directory under the scratch
volume's `data/` for any files left behind. Recover usable media and
remove that job's directory after confirming it has stopped. The worker
cleans stale sockets and empty directories at startup.

Deployments, including [key rotations](../livekit/README.md#key-rotation),
restart workers [by turns](../mesh/README.md#health-checks-and-rolling-restarts)
with `replicas.enable`. A stopping worker refuses new jobs and waits for
recordings and uploads to finish. The deployment continues in the
background after ten seconds by default. Set `idr.mesh.rolling.wait` to
change how long deployment waits. To bound the drain itself, set
`systemd.service.serviceConfig.TimeoutStopSec`. Jobs still running at
that deadline are interrupted. Stop and drain a worker before retiring
the machine. Keep old LiveKit keys valid through the longest expected
drain so that active recordings can reconnect.

With [telemetry](../telemetry/README.md), check the LiveKit Egress
dashboard for worker availability, recording outcomes and upload
failures. Alerts include disk-full errors and use of backup storage.
The host filesystem panel needs host and Egress metrics in the same
tenant. To alert before the scratch volume fills, set a threshold for
its mount point in the role. This example uses the mount above.

```nix
# nix/role/recordings/nixos-module.nix, in the recorder service
idr.telemetry.alerts.recordings.rules.ScratchLow = {
  expr = ''
    node_filesystem_avail_bytes{source="host", endpoint="node", mountpoint="/p1/scratch-${meta.id}"}
    / node_filesystem_size_bytes < 0.1
    and on (machine) up{source="recorder-${meta.id}", endpoint="livekit-egress"}
  '';
  for = "5m";
  annotations.summary = "Recording scratch space below 10% on {{ $labels.machine }}";
};
```
