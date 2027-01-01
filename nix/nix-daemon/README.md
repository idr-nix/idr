## Nix daemons of services

`modules.service.nix-daemon` runs a separate nix-daemon as an unprivileged
mesh workload beside the machine's nix-daemon. It has no host root
privileges. It keeps its own store paths under `root` instead of using
paths from the machine's store. The service's nix-daemon can read the
machine's store but cannot write to it. The role declares the workload's
mesh ID in its [metadata](../../docs/mk-role.md#role-metadata).

```nix
# nix/role/ci/flake-module.nix
idr.meta.roles.ci.farmBuildsId = "f2f2f2f2f2f2";
```

```nix
# nix/role/ci/nixos-module.nix
top: {config, lib, ...}: let
  meta = top.self.idr.meta.roles.ci;
  cfg = config.idr.roles.${meta.name};
  builds = config.system.services."farm-builds-${meta.id}".idr.nix-daemon;
in {
  key = toString ./nixos-module.nix;
  imports = [top.inputs.idr.modules.nixos.nix-daemon];
  options.idr.roles.${meta.name}.enable = lib.mkEnableOption "the CI machine";

  config = lib.mkIf cfg.enable {
    system.services."farm-builds-${meta.id}" = {
      imports = [top.inputs.idr.modules.service.nix-daemon];
      idr.mesh.id = meta.farmBuildsId;
      idr.envoy.gateways.outbound = {
        id = top.self.idr.meta.roles.egress.egressId;
        psk = {sopsFile = ./egress-psk.enc.json; key = "builds"; generate.wireguard.psk = true;};
        egress.forwardProxies.downloads.allowPublic = true;
      };
      idr.nix-daemon = {
        root = "/srv/farm-builds-${meta.id}";
        # idSlot = 12; # Only to resolve a collision on this machine.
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
    # Add these settings to an existing local Forgejo runner and user.
    system.services."ci-runner-${meta.id}" = {options, ...}: {
      # ... the runner's other settings
      idr.forgejo-runner = {
        packages = options.idr.forgejo-runner.packages.default ++ [config.nix.package];
        settings.runner.envs.NIX_REMOTE = builds.store;
      };
      systemd.services."job@".serviceConfig.SupplementaryGroups = [builds.group];
    };
    users.users.alice.extraGroups = [builds.group];
  };
}
```

The egress role imports the `outbound` entry's module and enables
`idr.forwardProxy`, as the Envoy guide's
[forward proxy](../envoy/README.md#forward-proxy-for-runtime-destinations)
does. Set `egress` for caches and `forwardProxy` for other fixed-output
build downloads. List the caches in `settings` or the machine's
`nix.settings`: IDR routes those through `egress`. The service's nix-daemon
does not inherit the machine's builders, build hooks or signing keys.
Set its own in `settings`. Use files that its user can read.

Add clients to `group`. They select the service's `store` with `NIX_REMOTE`
or `--store`. For the [Forgejo runner](../forgejo-runner/README.md), the
local job gets socket access. With a remote executor the Nix CLI travels
with the runner. Configure the store and its access where the worker runs.

Any client can use fixed-output builds to reach the service's mesh peers
and egress. These builds can request proxy variables when you set
`forwardProxy`. With `trusted`, clients can also import unsigned paths and
override many settings for their connections. They can run `post-build-hook`
as the service's nix-daemon user, which can read `netrcFile`. Give access
only to clients that you trust with this.

A `result` link uses `/nix/store/…`, even if only the service's store
contains the path. Read the files under `root` or use a Nix command that
reads store contents with `--store`. Keep `root` on its own dataset or
[declare it for Impermanence](../preset/README.md#persistent-data).

A deployment that changes the service's `settings` or the machine's
`nix.conf` restarts the service's nix-daemon. Its socket and existing
connections stay active.

Each service daemon gets a separate ID range after the host daemon's.
The machine option `idr.nix-daemon.buildSlots` sets how many builds each
range can accommodate across all clients. Each build slot reserves 65,536
UIDs and as many GIDs. By default the range matches the host's
`nix.settings.id-count`, normally 128 build slots. For example, to reserve
512 slots per service daemon, set this in the machine's configuration.

```nix
{
  idr.nix-daemon.buildSlots = 512;
}
```

Allow at least the largest `max-jobs` among the service daemons. A daemon
inherits the host's setting unless its own `settings.max-jobs` overrides it.
IDR checks `auto` on the target before a switch and when the daemon starts.
Allow headroom for concurrent clients and higher `-j` requests, which
share the same fixed allocation.

The unit name selects which range the daemon uses. If two names select the
same range, set `idSlot` on the new daemon to the free slot reported at
evaluation. Keep that setting when the other daemon leaves.

Before removing a daemon or changing its range, stop accepting new jobs
and let its clients disconnect. IDR [checks for surviving workers](../systemd/README.md#services-with-surviving-workers)
before the switch. Changing `idr.nix-daemon.buildSlots`, `nix.settings.start-id`
or `nix.settings.id-count` can affect every service daemon.

The machine's garbage collection does not reach the service's store.
Use `min-free` and `max-free` for automatic collection. Any client can
run `nix-store --store <store> --gc`.

A `result` link or profile protects its paths from collection only if the
daemon's user can reach it. Keep these links outside private homes,
`/var/lib/private`, `/tmp` and `/var/tmp`, in a directory that the machine
[keeps over a reboot](../preset/README.md#persistent-data). For example,
give `alice` write access to such a directory `/srv/results/alice` and let
the daemon's user enter every directory along that path. Then `alice` can
run `nix build --out-link /srv/results/alice/app`.
