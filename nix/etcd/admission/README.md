## Clients of a host member

A host member admits clients on other machines over WireGuard, without the
mesh and without a declaration for each machine. The clients of a group share
one configuration. Each machine that runs it makes a key of its own, registers
with the group's preshared key and renews its registration.

Add the groups to a [host member](../README.md#single-member).

```nix
# In the store role
system.services."store-${meta.id}" = {
  imports = [top.inputs.idr.modules.service.etcd];
  idr.dataDirs.default = {path = "/p1/store-${meta.id}"; requiredMount = true;};
  idr.etcd = {
    mode = "host";
    cluster = "main";
    name = "alpha";
    clusterToken = "application-etcd";
    clients.workers.psk = {
      sopsFile = ./workers.enc.json;
      key = "psk";
      generate.wireguard.psk = true;
    };
    clientNetwork = {
      privateKey = {
        sopsFile = ./alpha.enc.json;
        key = "private";
        generate.wireguard = {};
        rotate = null;
      };
      addresses = ["192.0.2.11" "2001:db8::11"];
    };
  };
};
```

The member advertises its generated `privateKey.publicKey` automatically.
For manual keys, set `publicKey` to the output of `wg pubkey` and use
`wg genpsk` for the group PSK.
Give each group a file of its own. For changing addresses use
[LAN discovery or rendezvous](../../connectivity/README.md) in place of
`addresses`.

In the client's role, give the proxy the endpoint of each member.

```nix
# nix/role/workers/nixos-module.nix
top: {config, lib, ...}: let
  meta = top.self.idr.meta.roles.workers;
  cfg = config.idr.roles.${meta.name};
  member = machine: machine.config.system.services."store-${top.self.idr.meta.roles.store.id}".idr.etcd;
  inherit (top.self.nixosConfigurations) alpha beta;
in {
  # ... generated role declarations
  imports = [top.inputs.idr.modules.nixos.etcd];

  config = lib.mkIf cfg.enable {
    system.services."etcd-proxy-${meta.id}" = {
      imports = [top.inputs.idr.modules.service.etcd-proxy];
      idr.etcd.proxy.endpoints = {
        alpha = (member alpha).clients.workers.endpoint;
        beta = (member beta).clients.workers.endpoint;
      };
      idr.network.links."jobs-${top.self.idr.meta.roles.jobs.id}".inbound.grpc = {proto = "tcp"; port = 2379;};
    };
  };
}
```

The machines connect through `idr.connectivity`. The clients reach only the
member's client port. Configure [users and roles](../README.md#users-and-roles)
to restrict what clients may do there. Without etcd authentication, any
admitted client can administer the cluster.

Members that share a machine need distinct `clientNetwork.wireguardPort` and
`clientNetwork.registrationPort` (default UDP 61011 and 61012).

### Limits

A group takes up to `maxRegistrations` replicas at a time, 64 by default. A
replica that has gone leaves its place after `idleSeconds`, 10 minutes by
default. A machine that restarts registers anew, so allow for twice the
replicas that can restart within that time.

Remove a group from `clients` and deploy the member to end the sessions of its
clients. All clients of a group hold the same preshared key. Use a group for
each project whose access you want to end separately.

### Rotate keys

Change a group's preshared key and deploy the member and its clients, in any
order. Both ends accept the previous key for `previousPskSeconds`. The
default is two days from promotion for a generated key and one day from
local installation for a manual key. Finish the deployment within that time. After a leak, use
`--force` for a generated key. For a manual key, set the overlap to zero and
replace the key in the same deployment. Changing the duration alone leaves a
running overlap in place. A client can reconnect once it has the new key.

The member's WireGuard key pair is its pinned identity. Keep it across
deployments and rotate the group PSKs for routine credential changes. If
you replace the identity, change `privateKey` and `publicKey` together and
deploy each member and its clients before changing the next member.
In a single-member cluster, plan for remote etcd access to pause until
both sides have the new identity. The local link stays available.

With [telemetry](../../telemetry/README.md), the `idr-etcd-registration`
source reports registration attempts, current peers, capacity and
handshakes. Alerts cover sustained invalid proofs, rejected admissions,
disconnected members and delayed maintenance.
