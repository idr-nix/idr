## Service environments

`idr.systemd.services.<name>.environment` sets environment variables of an existing
systemd service. Values can be strings, numbers, booleans, or
[runtime secret](../secrets/README.md) references:

```nix
idr.systemd.services.my-app.environment = {
  API_URL = "https://example.com";
  API_TOKEN = config.idr.secrets.api-token;
  WORKERS = 4;
  DEBUG = false;
};
```

Inside a modular service, set `idr.systemd.environment` on the service
itself. It applies to that instance's main unit. A nested service has its
own environment. For example, this worker uses a secret from its machine.

```nix
{config, ...}: {
  system.services.worker.idr.systemd.environment = {
    API_URL = "https://example.com";
    API_TOKEN = config.idr.secrets.api-token;
    WORKERS = 4;
  };
}
```

Plain values go into the unit's `Environment`. Secret values are written at runtime
to a generated `EnvironmentFile`, with trailing newlines removed, so they don't
appear in the Nix store. Booleans become `true` or `false`.

The service starts after IDR generates its secrets and restarts by default
when an environment secret changes. A unit with `restartIfChanged = false`,
as NixOS sets for Vault and OpenBao, keeps the old values until you restart
it. On reload, only the reload command gets the new values. Sending `SIGHUP`
leaves the running process's environment unchanged. Enable reload only if
the command applies the new values itself.

```nix
idr.systemd.services.my-app.reloadOnEnvironmentChange = true;
```

For a modular service, set `idr.systemd.reloadOnEnvironmentChange` inside the
service with its reload command.

The module is imported into [NixOS containers](../preset/README.md#nixos-containers)
with the other IDR modules.

## Modular service preset

The IDR NixOS module `systemd` makes the preset available to every
modular service. IDR application modules and mesh workloads enable it
by default. Other services keep their existing settings unless you enable
the preset on the service or set `idr.systemd.preset.enable = true` on
the machine. A service's own setting takes precedence.

```nix
{inputs, ...}: {
  imports = [inputs.idr.modules.nixos.systemd];
  system.services.orders = {
    idr.preset.enable = true;
    process.argv = ["/path/to/server"];
    systemd.service.serviceConfig = {
      AmbientCapabilities = ["CAP_NET_BIND_SERVICE"];
      MemoryDenyWriteExecute = false; # The server uses a JIT compiler.
    };
    systemd.services.backup.serviceConfig.ExecStart = "/path/to/backup";
    idr.slice.settings = {
      MemoryMax = "4G";
      CPUWeight = 200;
    };
  };
}
```

The main service and its helpers each get a dynamic user, a private
`/dev`, temporary directories, IPC and shared memory. The preset restricts
system calls, namespace creation, device access, executable memory and
writes to the host. Declare writable directories with systemd, for example
`StateDirectory`. The default capability set follows `AmbientCapabilities`.
The default socket families are Unix, IPv4 and IPv6. Include `AF_NETLINK`
in `RestrictAddressFamilies` for applications that enumerate interfaces.

Override individual settings in `serviceConfig`. To adjust `SystemCallFilter`
for one unit, start from the read-only `config.idr.preset.systemCallFilter`
in the modular service. It contains the preset's original list even when
the unit overrides the filter.

Set `idr.preset.enable = false`
to omit the preset or `idr.preset.units.backup.enable = false` to exempt
one helper, including its automatic slice placement. Nested modular
services choose their own preset.

Inside a modular service, `config.systemd.unit` gives the evaluated main
unit, including machine overrides. To share a setting with a child, use
`inherit (config.systemd.unit.serviceConfig) UMask;` in the child's
`systemd.service.serviceConfig` from the parent scope.

## Service slices

The preset groups `orders.service` and `orders-backup.service` in
`system-orders.slice`. A nested service `orders.services.database` gets
`system-orders-database.slice`. A dash inside a service name is escaped.
Set `idr.slice.enable` independently of the preset to enable or disable
grouping. Children inherit this setting. Disabled slices ignore their
settings. A unit's explicit `serviceConfig.Slice` takes precedence.

To share a slice, set the same full name without the `.slice` suffix.
The settings of participants merge with the machine's `systemd.slices`
using normal Nix priorities.

```nix
{config, ...}: {
  system.services = {
    orders.idr.slice = {
      enable = true;
      name = "system-shop";
      settings.MemoryMax = "4G";
    };
    indexer.idr.slice = {
      enable = true;
      name = config.system.services.orders.idr.slice.name;
    };
  };
}
```

Limits on a slice cover all its descendants. Weights divide resources
between siblings. A live switch applies slice limits in place and
restarts services that move to another slice. Drain surviving workers
before a move.

## Timers and path units of modular services

Besides `systemd.services` and `systemd.sockets`, a
[modular service](https://nixos.org/manual/nixos/unstable/#modular-services) can
declare `systemd.timers` and `systemd.paths`. Like the other units, each gets
the modular service's name as a prefix, and starts the unit that
`systemd.services` declares under the same name:

```nix
system.services.my-app = {
  process.argv = [(lib.getExe pkgs.my-app)];

  # my-app-cleanup.timer starts my-app-cleanup.service daily.
  systemd.timers.cleanup = {
    wantedBy = ["timers.target"];
    timerConfig.OnCalendar = "daily";
  };
  systemd.services.cleanup.serviceConfig = {
    Type = "oneshot";
    ExecStart = "${lib.getExe pkgs.my-app} cleanup";
  };

  # my-app-import.path starts my-app-import.service when the file changes.
  systemd.paths.import = {
    wantedBy = ["paths.target"];
    pathConfig.PathChanged = "/var/lib/my-app/incoming.json";
  };
  systemd.services.import.serviceConfig = {
    Type = "oneshot";
    ExecStart = "${lib.getExe pkgs.my-app} import /var/lib/my-app/incoming.json";
  };
};
```

`my-app.service` itself runs as before.

## Data directories of modular services

A role can choose storage independently for each state directory a service
declares. Existing modules use the name `default`. This example places the
main data on a ZFS dataset and an archive on a shared filesystem mounted
at `/persist`. Both inherit [POSIX ACL support](../preset/README.md#persistent-data)
from the generated `p1` pool.

```nix
# In the role's NixOS module
config = lib.mkIf cfg.enable {
  disko.devices.zpool.p1.datasets.my-app.type = "zfs_fs";
  system.services.my-app = {
    imports = [top.inputs.application.modules.service.my-app];
    idr.dataDirs = {
      default = {
        path = "/p1/my-app";
        requiredMount = true;
      };
      archive = {
        path = "/persist/my-app-archive";
        requiredMount = "/persist";
      };
    };
  };
};
```

Set `requiredMount = true` when the directory itself is a mount point, or give
the mount point of the containing filesystem. IDR checks it before
preparing the directory. Use this for native ZFS mounts. If the pool
mounts at `/p1`, the child dataset above mounts at `/p1/my-app`. For a
custom location, set the dataset's `options.mountpoint` and use that path.
If the filesystem is supplied from outside the machine, declare an
[external mount](#mount-providers) or set `allowExternalMount = true` next
to `requiredMount` for this consumer alone. IDR still checks the mount at
startup.

Give each mapping a dedicated directory. IDR keeps it owned by root with
mode `0700` and bind-mounts its `data` subdirectory onto the matching
systemd state directory. Here the archive files live under
`/persist/my-app-archive/data`. Omit a mapping to keep ordinary systemd
storage for that directory. Migrate existing files before switching paths
if you need them at the new location.

In the service module, name each directory and configure the application
to use it. With `DynamicUser`, declare the private host paths shown below.
For a static user, use paths under `/var/lib` directly.

```nix
idr.stateDirectories = {
  default = "/var/lib/private/my-app";
  archive = "/var/lib/private/my-app-archive";
};
systemd.service.serviceConfig = {
  DynamicUser = true;
  StateDirectory = ["my-app" "my-app-archive"];
};
```

When adding a directory in a role, extend both declarations and the
application settings together. Each unit depends only on the mounts for
its own `StateDirectory` entries. With multiple entries, systemd passes
`STATE_DIRECTORY` as a colon-separated list.

## Mount providers

IDR discovers systemd mounts and Disko ZFS filesystems. When a service
mounts storage itself, register the host path it supplies. In a modular
service, give the helper's name or omit `unit` for the main service.
The [Ceph client](../ceph/README.md#clients) registers its mounts for you.

```nix
{
  system.services.storage.idr.mountProviders."/srv/storage".unit = "attach";
  system.services.worker.idr.dataDirs.default = {
    path = "/srv/storage/worker";
    requiredMount = "/srv/storage";
  };
}
```

For an ordinary systemd service, register its full unit name on the
machine. Use `external` for a mount supplied by a parent environment.

```nix
{
  idr.mountProviders = {
    "/srv/archive".unit = "archive.service";
    "/srv/import".external = true;
  };
  idr.systemd.requiredPaths.indexer = ["/srv/archive/index.json"];
}
```

List the paths an ordinary service needs under `idr.systemd.requiredPaths`,
using its name without `.service`. The example waits for the storage backing
`index.json` so the indexer can read or create the file.

Consumers wait for all providers along their path. A provider restart
stops its consumers before detaching storage and brings them back after
attachment. The provider controls retries. Stopping a waiting consumer
cancels its request. Keep `requiredMount` when the directory must never
fall back to the filesystem underneath, even if you remove the provider.

## Shared mounts

Give modular services on one machine the same mount name to share a
directory and the filesystems mounted below it. Each unit has its own
mount namespace. In this example, a mount made by `worker` below
`/run/jobs` appears under `/run/input` in `indexer` and its `scan` helper.

```nix
{
  system.services = {
    worker.idr.sharedMounts.jobs = {
      source = "/srv/storage/jobs";
      requiredMount = "/srv/storage";
      create.enable = true;
      target = "/run/jobs";
      propagation = "bidirectional";
    };
    indexer.idr.sharedMounts.jobs = {
      target = "/run/input";
      units.scan = {};
      onChange = "reload";
    };
  };
}
```

Declare the source once. The group merges the source, scope, creation
settings, mount requirement and additional provider services (`requires`)
with normal Nix priorities. Disabled services can supply these settings.
For an ordinary directory, omit `requiredMount`. The same
[provider rules](#mount-providers) apply as for data directories.

The default `private` group receives host mounts. Use `scope = "host"`
to publish mounts back to the host. Each unit receives mount events by
default. Set `propagation = "bidirectional"` on units that publish them.
Both modes permit writes according to filesystem permissions. Configure
a read-only source on the host if needed.

The main target defaults to the source. Helpers opt in by relative name
and inherit only the target. Use disjoint targets in each unit. IDR
creates missing target directories and leaves them in place. A mount
hides existing files there until you remove it.

With `create.enable`, IDR manages the source directory itself. It defaults
to `root`, a group shared by the participating units, mode `2770` and a
default POSIX ACL for group writes. Set `create.defaultAcl = false` for
filesystems without ACLs. If you set `create.group`, grant membership
yourself. Groups using the same source must agree on directory settings.
For rolling restarts (`stopIfChanged = false`), keep a stable explicit
group if stop hooks need group access to the outgoing source. NixOS
installs the new group membership before those hooks run.

All service commands, including reload and stop hooks, receive their
mounts. Private groups survive stops and restarts while their storage
is available. Before changing a source or removing it, unmount child
filesystems and close files in the old tree.

On a switch, `onChange` defaults to `"none"` for programs that reopen
files. Use `"reload"` or `"restart"` for programs that cache them. A first
attachment or a change to propagation, group membership or storage
dependencies can require a restart. So can replacing a mount that
contains the working directory. An active oneshot with `RemainAfterExit` runs again when its
mounts change. Mount events within the tree need no service action.

## Services with surviving workers

A delegated service with `KillMode=process` or `KillMode=none` can leave
workers running after its main process exits. IDR checks its cgroup,
including subgroups, before a live switch removes or disables the unit,
moves it to another slice or network namespace, or changes its storage. Drain
the workers first. With `KillMode=none`, stop the main process too.
An ordinary daemon restart can keep the workers running.

Use `idr.drain.check` when the service also has work outside its cgroup
or accepts new work during deployment. In this example the application
maintains a marker while admission is closed and all jobs have finished.

```nix
{pkgs, ...}: {
  system.services.jobs.idr.drain = {
    check = ["${pkgs.coreutils}/bin/test" "-f" "/run/jobs/drained"];
    timeoutSeconds = 60;
    triggers = ["/run/jobs/control.sock"];
    units.import.check = ["${pkgs.coreutils}/bin/test" "-f" "/run/jobs/import-drained"];
  };
}
```

Keep admission closed from before the check until the switch completes.
Use a read-only check. IDR runs the outgoing unit's command as root on
the host while that unit is active, including during a dry run. A failure
or timeout blocks the switch before services stop. Each check uses the
outgoing unit's `timeoutSeconds`, which defaults to 30.
List additional values that require a drain in `triggers`. Helpers use
their relative names under `units`.
