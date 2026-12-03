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

For a modular service that supports `idr.dataDir`, set it to a dedicated
directory on persistent storage. If the pool's root dataset has mountpoint
`/p1`, ZFS automatically mounts its child `p1/my-app` at `/p1/my-app`.

```nix
# In the role's NixOS module
config = lib.mkIf cfg.enable {
  disko.devices.zpool.p1.datasets.my-app.type = "zfs_fs";
  system.services.my-app = {
    imports = [top.inputs.application.modules.service.my-app];
    idr.dataDir = "/p1/my-app";
    idr.dataDirMount = true;
  };
};
```

Once ZFS has mounted the dataset, IDR creates `/p1/my-app/data` if needed
and bind-mounts that subdirectory onto the service's systemd state directory.
The service writes there as usual. On the host, its files are under
`/p1/my-app/data`, and `/p1/my-app` is owned by root with mode `0700`.

Set `idr.dataDirMount = true` when the data directory is itself a mount
point. For a subdirectory of a mounted filesystem, set it to the mount
point, for example `idr.dataDirMount = "/persist";` with
`idr.dataDir = "/persist/my-app";`. IDR checks that the filesystem is
mounted before preparing the directory. Use this check for native ZFS
mounts, whose mount units may appear only once ZFS mounts them.

For a custom ZFS path, set the dataset's `options.mountpoint` and give
`idr.dataDir` the same path. Paths must be normalized, absolute and in
printable ASCII outside the Nix store, with dollar signs omitted. Changing
`idr.dataDir` makes the next start use the new `data` subdirectory. Migrate
existing state before switching if you need it in the new location.

To support `idr.dataDir` in a service module, set `idr.stateDirectory` to the
host path of its systemd `StateDirectory`. With `DynamicUser`, use the
private path shown here. For a static user, use `/var/lib/my-app`.

```nix
idr.stateDirectory = "/var/lib/private/my-app";
systemd.service.serviceConfig = {
  DynamicUser = true;
  StateDirectory = "my-app";
};
```
