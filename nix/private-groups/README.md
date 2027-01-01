## Private groups

IDR creates a group for each resource that needs its own permissions, such
as a secret, a managed shared directory or a Nix daemon's client socket.
Several services can use the same resource.

A machine or role can also declare a group, with the NixOS module
`private-groups`. Give its owner a descriptive name so that a collision
reports both resources. Declare the group once and refer to it by name
wherever it grants access.

```nix
# In the reports role
idr.privateGroups = [{
  name = "reports-readers-${meta.id}";
  owner = "weekly reports";
}];
systemd.services."dashboard-${meta.id}".serviceConfig.SupplementaryGroups = ["reports-readers-${meta.id}"];
```

For a persistent system user, declare the account in `users.users` on the
machine and name it in its primary group's `user` field. Services with
`DynamicUser` need no account declaration.

```nix
{
  users.users.archiver = {isSystemUser = true; group = "archives";};
  idr.privateGroups = [{
    name = "archives";
    user = "archiver";
    owner = "daily archive";
  }];
}
```

With the default NixOS users activation script, IDR assigns new UIDs and
GIDs independently in 55000–59999. Set both bounds on the machine to
choose another range. For a fixed ID, set `users.users.<name>.uid` or
`users.groups.<name>.gid` when creating the account.

```nix
# nix/machine/<name>/configuration.nix
top: {...}: {
  idr.privateIdRange = {from = 54000; to = 54999;};
  users.groups."reports-readers-${top.self.idr.meta.roles.reports.id}".gid = 53001;
}
```

Existing users and groups keep their IDs. NixOS removes retired accounts
and reserves their IDs for rollback. Preserve `/var/lib/nixos` across boots
as the IDR preset does. If the range fills, expand it before adding more
groups. Machines using systemd-sysusers or userborn use that backend's
allocator.

Machines with older [runtime secrets](../secrets/README.md#private-groups)
can move those groups out of the system range during a reboot.
