## ClamAV signature mirror

Run one [private mirror](https://docs.clamav.net/appendix/CvdPrivateMirror.html)
for a fleet of [ClamAV scanners](../clamav/README.md). Only the mirror
needs access to the upstream databases. Each scanner keeps its own copy
and can start and scan while the mirror is down.

### Download and serve signatures

Use the same [pinned seed](../clamav/README.md#signatures-and-updates)
on the mirror and scanners. For the official feed, FreshClam checks the
TXT record at `current.cvd.clamav.net` and downloads updates through an
[Envoy egress](../envoy/README.md#gateways). Give the mirror a client
on a [PowerDNS Recursor](../pdns-recursor/README.md#dns-for-mesh-workloads)
that resolves public names. The `mirror` role declares the mirror's mesh ID
in its [metadata](../../docs/mk-role.md#role-metadata).

```nix
# nix/role/mirror/flake-module.nix
idr.meta.roles.mirror.mirrorId = "444444444444";
```

```nix
# In the resolver service on dns1
idr.pdns-recursor.clients.mirror = {
  meshId = top.self.idr.meta.roles.mirror.mirrorId;
  psk = {sopsFile = ./mirror-dns.enc.json; key = "psk"; generate.wireguard.psk = true;};
};

# In the mirror role on mirror1
system.services."mirror-${meta.id}" = {
  imports = [
    top.inputs.idr.modules.service.clamav-mirror
    top.inputs.idr.modules.service.envoy-gateways
    top.self.nixosConfigurations.dns1.config.system.services."resolver-${top.self.idr.meta.roles.resolver.id}".idr.pdns-recursor.clients.mirror.module
  ];
  idr.mesh.id = meta.mirrorId;
  idr.pdns-recursor-client.mirror.forward = ["current.cvd.clamav.net"];
  idr.envoy.gateways.outbound = {
    id = top.self.idr.meta.roles.egress.egressId;
    psk = {sopsFile = ./mirror-egress.enc.json; key = "psk"; generate.wireguard.psk = true;};
    egress.hosts = ["database.clamav.net:443"];
  };
  idr.dataDirs.default = {path = "/persist/clamav-mirror-${meta.id}"; requiredMount = "/persist";};
  idr.clamav-mirror = {
    port = 8080;
    seed = top.inputs.clamav-seed.outPath;
    interval = "4h";
    settings = {};
    clients.scanner = {
      meshId = top.self.idr.meta.roles.antivirus.antivirusId;
      psk = {sopsFile = ./scanners.enc.json; key = "psk"; generate.wireguard.psk = true;};
    };
  };
};

# In the egress service, alongside its existing gateway settings
imports = [
  top.self.nixosConfigurations.mirror1.config.system.services."mirror-${top.self.idr.meta.roles.mirror.id}".idr.envoy.gateways.outbound.module
];
idr.network = {
  dns.upstream = "physical";
  links.physical.routes = top.idr-lib.uplinkRoutes {https = {proto = "tcp"; port = 443;};};
};
```

Use `freshclam.conf` names in `settings` and `package` for a compatible
ClamAV build. FreshClam can apply incremental updates and compress the
resulting databases. Set `settings = null;` to skip downloads and update
by deploying newer seeds.

For a different upstream, set `settings.PrivateMirror` and adjust the
egress grant. Give `clientCertificate` and a
[secret](../secrets/README.md#secrets-in-module-options) for `clientKey`
together if the upstream requires them. On rotation, keep both certificates
valid until the mirror has fetched an update with the new one.

### Connect the scanners

Import the client module into the
[scanner role](../clamav/README.md#two-active-scanners) on every replica.
It sets `PrivateMirror` and turns off patch downloads on the scanners.

```nix
# In the antivirus service, whose feed this replaces
imports = [
  top.self.nixosConfigurations.mirror1.config.system.services."mirror-${top.self.idr.meta.roles.mirror.id}".idr.clamav-mirror.clients.scanner.module
];
idr.clamav.feed = {
  seed = top.inputs.clamav-seed.outPath;
  interval = "4h";
};
```

[Generate the peer keys](../secrets/README.md#generate-a-sops-value)
and deploy the roles together. The mesh encrypts the HTTP connections.
Scanners check database headers with HTTP range requests and fetch whole
databases when a newer version is available.

### Operation

Keep the mirror's [data directory](../systemd/README.md#data-directories-of-modular-services)
across boots. To replace the machine, move that directory with the role or
start the replacement with a recent seed. For an immediate update, run
`systemctl start mirror-<role-id>-freshclam.service` on the mirror, then
`systemctl start antivirus-<role-id>-freshclam.service` on a scanner.
With [monitoring](../../docs/monitoring.md), watch for failed updates
and stale signatures on both the mirror and scanners.
