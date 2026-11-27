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
