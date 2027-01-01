## LAN discovery

A machine finds the machines it trusts on its local network, without a
DHCP reservation or a server, and follows them when their addresses
change. Each has a signing key of its own. An address counts only after
the machine behind it has signed a fresh challenge for that address, so
other devices on the network can claim a machine's identity but not
prove it.

### Advertise a machine

Enable announcements on the machine called `alpha`.

```nix
top: {...}: {
  imports = [top.inputs.idr.modules.nixos.connectivity];
  idr.connectivity.lan.advertise = true;
}
```

Then enter the development shell again. It adds the key to the machine's
`secrets.enc.json`, which you commit before deploying. The machine
announces an opaque ID derived from the public key.

### Trust a machine

A machine called `laptop` looks for those listed as `peers`. Give each one
the name to use on the laptop.

```nix
top: {...}: {
  imports = [top.inputs.idr.modules.nixos.connectivity];
  idr.connectivity.lan.peers.alpha =
    top.self.nixosConfigurations.alpha.config.idr.connectivity.lan.endpoint;
}
```

For a machine of another project, take `endpoint` from that project's flake
input. A machine that only looks for others needs no key and announces
nothing. For both directions, give each machine `advertise` and the other
as a peer.

With IDR networking and `services.resolved.enable`, `alpha.lan.idr`
resolves on `laptop` to the IPv4 and IPv6 addresses that Alpha proves
on the same network. Only `laptop` itself answers for
`lan.idr`, and no such query leaves it. An address disappears within 25
seconds after the machine stops proving it. The usual `.local` names are
unrelated and prove nothing.

Keep using SSH host keys, TLS or WireGuard to authenticate connections
to the discovered address.

To resolve the names in an [application namespace](../../network/README.md),
forward its queries for `lan.idr`.

```nix
# In the app role, in idr.network.namespaces."app-${meta.id}"
dns.zones."lan.idr".upstream = "physical";
```

### Networks

Discovery uses multicast DNS on all uplinks and stays within the local
network. Wi-Fi client isolation blocks it. Use `interfaces` to select
particular uplinks.

```nix
{
  idr.connectivity.lan.interfaces = ["enp1s0"];
}
```

The module opens UDP port 5353 for multicast on these uplinks and, on a
machine that advertises itself, `port` for the challenges.

### Rotate the key

[`idr-rotate-keys`](../../../docs/key-rotation.md) replaces the key when
it is due, by default after 90 days. Commit the result and deploy the machine
and all machines that trust it in any order, within `retainFor` of the first.
The default of 48 hours leaves a day of margin for a 24-hour deployment.
Machines of other projects first need the updated flake input. Each machine
goes on using the previous key for that long after its own deployment, so
the addresses stay available. Rotate again only once all have been deployed
and that time has passed.

If a key may have leaked, set `retainFor = 0` on its machine in the same
deployment. The machines that trust it then lose the address until they and
the machine both have the new key.

### Monitoring

With [telemetry](../../telemetry/README.md), the source
`idr-connectivity-lan` counts queries, challenges, rejected signatures and
CPU time, and shows how many addresses each peer has. Its alerts tell when
a device keeps claiming to be a trusted machine, and when discovery is
overloaded, slow or no longer measured.
