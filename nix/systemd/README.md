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

Plain values go into the unit's `Environment`. Secret values are written at runtime
to a generated `EnvironmentFile`, with trailing newlines removed, so they don't
appear in the Nix store. Booleans become `true` or `false`.

The service starts after IDR's secrets are generated. When a secret value changes,
the service is reloaded if it defines a reload command, otherwise restarted. Set
`reloadOnEnvironmentChange` to choose explicitly:

```nix
idr.systemd.services.my-app.reloadOnEnvironmentChange = false;
```

The module is imported into [NixOS containers](../preset/README.md#nixos-containers)
with the other IDR modules.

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
at `/persist`.

```nix
# In the role's NixOS module
config = lib.mkIf cfg.enable {
  disko.devices.zpool.p1.datasets.my-app.type = "zfs_fs";
  system.services.my-app = {
    imports = [top.inputs.application.modules.service.my-app];
    idr.dataDirs = {
      default = {
        path = "/p1/my-app";
        mount = true;
      };
      archive = {
        path = "/persist/my-app-archive";
        mount = "/persist";
      };
    };
  };
};
```

Set `mount = true` when the directory itself is a mount point, or give
the mount point of the containing filesystem. IDR checks it before
preparing the directory. Use this for native ZFS mounts. If the pool
mounts at `/p1`, the child dataset above mounts at `/p1/my-app`. For a
custom location, set the dataset's `options.mountpoint` and use that path.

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
