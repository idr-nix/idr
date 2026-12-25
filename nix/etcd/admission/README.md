## Clients of a host member

A host member admits clients on other machines over WireGuard, without the
mesh and without a declaration for each machine. The clients of a group share
one configuration. Each machine that runs it makes a key of its own, registers
with the group's preshared key and renews its registration.

Add the groups to a [host member](../README.md#single-member).

```nix
system.services.store = {
  imports = [top.inputs.idr.modules.service.etcd];
  idr.dataDirs.default = {path = "/p1/store"; requiredMount = true;};
  idr.etcd = {
    mode = "host";
    cluster = "main";
    name = "alpha";
    clusterToken = "application-etcd";
    clients.workers.psk = {sopsFile = ./workers.enc.json; key = "psk";};
    clientNetwork = {
      privateKey = {sopsFile = ./alpha.enc.json; key = "private";};
      publicKey = "<WireGuard public key>";
      addresses = ["192.0.2.11" "2001:db8::11"];
    };
  };
};
```

Make the private key with `wg genkey`, its public key with `wg pubkey` and the
preshared key of each group with `wg genpsk`. Give each group a file of
its own. For changing addresses use [LAN discovery or rendezvous](../../connectivity/README.md)
in place of `addresses`.

In the client's role, give the proxy the endpoint of each member.

```nix
top: {...}: let
  member = machine: machine.config.system.services.store.idr.etcd;
  inherit (top.self.nixosConfigurations) alpha beta;
in {
  imports = [top.inputs.idr.modules.nixos.etcd];
  system.services.etcd-proxy = {
    imports = [top.inputs.idr.modules.service.etcd-proxy];
    idr.etcd.proxy.endpoints = {
      alpha = (member alpha).clients.workers.endpoint;
      beta = (member beta).clients.workers.endpoint;
    };
    idr.network.links.jobs.inbound.grpc = {proto = "tcp"; port = 2379;};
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
order. Both ends accept the previous key for `previousPskSeconds` after their
own deployment, a day by default. Deploy all of them within that time. After a
leak, set it to zero and replace the key in the same deployment. Changing
the duration alone leaves a running overlap in place. A client can reconnect
once it has the new key.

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
