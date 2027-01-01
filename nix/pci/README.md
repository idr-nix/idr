## PCI device assignments

Import the NixOS modules `pci` and `systemd`. Define a device once on
the machine and claim it by name in a modular service, or put the same
settings directly in the claim.

```nix
# nix/machine/<name>/configuration.nix
top: {...}: {
  imports = with top.inputs.idr.modules.nixos; [pci systemd];

  idr.pci.devices.gpu = {
    address = "0000:41:00.0";
    vendorId = "10de";
    deviceId = "2684";
    driver = "vfio-pci";
    bindOnlyDevices = ["0000:41:00.1"];
  };
}
```

```nix
# nix/role/viewer/nixos-module.nix, in config = lib.mkIf cfg.enable { ... }
system.services."viewer-${meta.id}" = {
  idr.preset.enable = true;
  process.argv = ["/path/to/viewer"];
  idr.pci.devices.gpu = {};
};
```

Enable the IOMMU in the firmware for VFIO. Deploy the boot configuration
and reboot for the initial reservation or when a host driver still owns a
function. IDR checks the optional vendor and device IDs before binding.
Declare every function in the IOMMU group, except PCI bridges, for the same
consumers. Include companion functions that the guest does not use in
`bindOnlyDevices`.

IDR grants the service access to its VFIO group and mounts the device
nodes in its private `/dev`. Declare additional devices such as `/dev/kvm`
with systemd's `DeviceAllow` and, for a private `/dev`, `BindPaths`.

### Native drivers

The default driver setting, `"host"`, reserves the function for the
consumer and leaves driver selection to the host. List the device nodes
the program uses. Prefer stable udev symlinks when numbering can change.

```nix
# nix/role/encoder/nixos-module.nix, in config = lib.mkIf cfg.enable { ... }
system.services."encoder-${meta.id}" = {
  process.argv = ["/path/to/encoder"];
  systemd.service.serviceConfig.ExecReload = "/path/to/encoderctl reload";
  idr.pci.devices."render-${meta.id}" = {
    address = "0000:43:00.0";
    deviceNodes."/dev/dri/by-path/pci-0000:43:00.0-render" = "rw";
    managePermissions = true;
    required = false;
    onChange = "reload";
    onLoss = "continue";
  };
};
```

Use `"r"`, `"w"` or `"rw"`. By default the service needs the ordinary
Unix permissions, for example membership in the render group. Set
`managePermissions` to grant access through a POSIX ACL.

### Sharing and transferring devices

The service owns the assignment. Include helpers by relative name in
`idr.pci.units`. Services that share ownership set the same `idr.pci.owner`
and claim the same device. With `scope = "slice"`, ownership defaults to
the [slice name](../systemd/README.md#service-slices) and the device
policy applies to its entire subtree.

```nix
# nix/role/worker/nixos-module.nix, in config = lib.mkIf cfg.enable { ... }
system.services."worker-${meta.id}" = {
  process.argv = ["/path/to/worker"];
  systemd.services.dispatch.serviceConfig.ExecStart = "/path/to/dispatch";
  idr.slice = {
    enable = true;
    settings.DevicePolicy = "closed";
  };
  idr.pci = {
    scope = "slice";
    units = ["dispatch"];
    devices.gpu = {};
  };
};
```

For a container runtime that creates its own device nodes, also set
`idr.pci.vfioMknod = true` and give it `CAP_MKNOD`. It can then create
nodes for its assigned VFIO devices.

Declare a persistent slice policy to keep device restrictions when the
last claim is removed. Each consuming unit still needs access to the
device files. A restricted ancestor slice must also permit the devices.

Drain the old owner's work and close device handles before reassignment.
Also stop a service before removing one of its device nodes, narrowing a
node's mode or taking a unit out of `idr.pci.units`: a deployment refuses
these while the service has the node open.
Use [drain checks](../systemd/README.md#services-with-surviving-workers)
for work outside the service cgroup. These checks run as root on the host,
including before a hardware change stops or restarts a consumer. A failed
check blocks that action. A machine declaration retains its driver while
unclaimed. Remove the declaration to release the function.

A required device blocks startup and deployment when absent. A running
consumer continues after loss unless `onLoss = "stop"` asks IDR to stop
it until recovery. On a change, `onChange` selects `"none"` (the default),
`"reload"` or `"restart"`. A new private mount or supplementary group
requires a restart, and so does a consumer that is still starting. IDR
reconciles at boot, on switch and on hardware events. A timer retries
recoverable failures every 15 minutes.

### Monitoring

On machines with declared PCI devices, a [telemetry collector](../telemetry/README.md)
reads the source `pci`. It reports presence, identity, driver and readiness
per device, and the result of the last attempt to apply the assignments.
The [default alerts](../telemetry/README.md#alerts) in the `idr-pci` group
wait five minutes.

- `IdrPciDeviceUnavailable` names the machine, device, driver and owner.
  A device with no consumer has the owner `(unclaimed)`.
- `IdrPciReconciliationFailed` reports a failed or interrupted attempt
  without a device diagnosis, for example when an open handle prevents
  a transfer. Check `journalctl -u idr-pci-apply -u idr-pci-reconcile`.

| Device alert reason | Meaning |
|---|---|
| `missing` | A required function is absent |
| `identity` | The vendor or device ID differs from the declaration |
| `driver` | A host driver still owns a function reserved for VFIO |
| `incomplete` | IDR cannot prepare a required device or a present VFIO device, for example because its IOMMU group includes an undeclared function |

An absent optional device raises neither alert. A successful
reconciliation clears both, even if the optional device is still absent.
