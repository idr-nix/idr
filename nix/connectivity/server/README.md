## Connectivity server

Machines that cannot reach each other directly find a path through a server
that both can reach. It runs NATS, over which they exchange their addresses,
and [coturn](../../coturn/README.md), which tells them their public address
(STUN) and relays between them (TURN). It needs neither etcd nor the mesh, so
machines can use it to make their first connection.

### Run the server

Run it on a machine with a public address. In the role, declare a
[certificate](../../idr/certs/README.md#use-a-certificate) for the server's DNS
name and give each group of machines passwords in a SOPS file of its own.

```nix
# nix/role/connectivity/nixos-module.nix
top: {config, lib, ...}: let
  meta = top.self.idr.meta.roles.connectivity;
  cfg = config.idr.roles.${meta.name};
in {
  key = toString ./nixos-module.nix;
  imports = [top.inputs.idr.modules.nixos.connectivity-server];
  options.idr.roles.${meta.name}.enable = lib.mkEnableOption "the connectivity server";

  config = lib.mkIf cfg.enable {
    system.services."connectivity-${meta.id}" = {
      imports = [top.inputs.idr.modules.service.connectivity-server];
      idr.connectivity = {
        domain = "connectivity.example.com";
        certificate = top.config.idr.secrets."tls-${meta.id}".certificate;
        public.sources = top.idr-lib.allNetworks;
        clients = {
          beta = {
            natsPassword = {sopsFile = ./beta.enc.json; key = "nats"; generate.password = {};};
            turnPassword = {sopsFile = ./beta.enc.json; key = "turn"; generate.password = {};};
          };
          alpha = {
            natsPassword = {sopsFile = ./alpha.enc.json; key = "nats"; generate.password = {};};
            turnPassword = {sopsFile = ./alpha.enc.json; key = "turn"; generate.password = {};};
          };
        };
      };
    };
  };
}
```

NATS and TURN each run in a private network namespace of their own. The server
publishes the following ports to `public.sources`.

| Option | Default | Use |
|---|---|---|
| `natsPort` | 4222, TCP | NATS with TLS |
| `port` | 3478, UDP | STUN and TURN |
| `tlsPort` | 5349, UDP and TCP | STUN and TURN with DTLS and TLS |

For a [private issuer](../../idr/certs/README.md#certificate-authorities),
set `caFile` to `top.config.idr.secrets."root-${top.self.idr.meta.roles.pki.id}".certificate.caBundle`.
Clients receive the public trust bundle through the endpoint.

### Groups

Each group has passwords you can revoke independently. Machines in different
groups can exchange addresses and relay to each other. Their service rules
and WireGuard keys still decide who can connect.

Both passwords are optional. Without `turnPassword`, a group can still use STUN,
but gets no relays. Without `natsPassword`, it has no access to NATS. If no group
has one, the server runs coturn alone and publishes no NATS port. The development
shell initializes the generated passwords. Manual passwords must fit on
one line and cannot end with a semicolon.

Each machine takes the endpoint of its group from the server's configuration.
It becomes a recipient of the group's SOPS file.

```nix
# Beta
top: {...}: let
  server = top.self.nixosConfigurations.public-1.config.system.services."connectivity-${top.self.idr.meta.roles.connectivity.id}";
in {
  imports = [top.inputs.idr.modules.nixos.connectivity];
  idr.connectivity = {
    enable = true;
    server = server.idr.connectivity.clients.beta.endpoint;
  };
}
```

On Alpha use `server.idr.connectivity.clients.alpha.endpoint`.
For [separate servers or backups](../README.md#between-networks), take
`clients.beta.endpoints.stun`, `clients.beta.endpoints.turn` and
`clients.beta.endpoints.nats` individually. Each group exports only the
protocols it can use.

Both ends need TURN access on the same server for a relay. NATS access
lets them find each other before either knows a working address.

### Rotate a password

Run [`idr-rotate-keys --generated`](../../../docs/key-rotation.md#generated-secrets)
and deploy the server and the group's machines in any order. NATS and TURN rotate independently.

The server gives the new password to the user that does not have the old one.
Sessions with the old password go on for `retainFor` seconds, by default
two days from promotion for generated credentials and one day from
installation otherwise,
and clients can still connect with it. After that, only the new password works,
and NATS ends the sessions that still use the old one. Deploy all of the group's
machines within that time, and wait for it to pass before the next rotation.
A new installation that has only the new password can connect once the
server receives it.

A renewed certificate takes effect with its deployment, without a restart.

To revoke a group's access without the overlap, remove the group. Relays that
its machines already hold go on until you restart
`connectivity-<role-id>-turn.service`.

### Limits and settings

Relays only connect machines that both hold a relay on this server. Each uses
one of 10000 ports. Set coturn's own options in the nested service `turn`
and the NATS server's in `nats.settings`.

```nix
# nix/role/connectivity/nixos-module.nix, in the connectivity service
services.turn.idr.coturn.settings = {
  user-quota = 200;
  max-bps = 2500000;
};
idr.connectivity.nats.settings.max_connections = 1000;
```

`user-quota` counts the relays of a whole group, whose machines share a user. During
a rotation, each of the group's two users has the quota.

After a [coturn upgrade](../../coturn/README.md#deployments), a machine
that keeps renewing its relay can keep the old process running indefinitely.
To stop replaced processes after a day, set
`services.turn.idr.coturn.drainLimit = 86400;` in the service above. This
interrupts any relays they still hold while the machines reconnect.

### Monitoring

On a machine with a [telemetry collector](../../telemetry/README.md), the
service reports the metrics of NATS (`gnatsd_*`), and `turn` those of the
[TURN gateway](../../coturn/README.md#monitoring). Alerts fire when NATS does
not answer, drops slow clients or nears its connection limit.
