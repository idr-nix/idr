## Renovate

[Renovate](https://docs.renovatebot.com/) opens pull requests for
dependency updates. The example scans one [Forgejo](../forgejo/README.md)
repository daily. Its maintainers review the changes and can test them
with [Forgejo Runner](../forgejo-runner/README.md).

### Connect Forgejo and a registry

Give a dedicated bot account a full name, an email address and write
access to the repositories it maintains. Under **Settings → Applications**,
create a [personal access token](https://docs.renovatebot.com/modules/platform/forgejo/)
with `write:repository`, `write:issue`, `read:user` and `read:organization`.
For Forgejo packages also grant `read:package`. Store only the token in
[SOPS](../secrets/README.md#read-a-sops-secret).

Here the HTTPS ingress serves `git.example.com`. A separate
[Envoy forward proxy](../envoy/README.md#forward-proxy-for-runtime-destinations)
with `idr.forwardProxy.enable` and `idr.envoy.caSecret` lets Renovate
reach the npm registry. Give each mesh peer its own PSK file. Use a
dedicated grant that authenticates Renovate by mesh address alone.

```nix
# In the updates role on ci1
system.services.deps = {
  imports = [top.inputs.idr.modules.service.renovate];
  idr.mesh.id = updatesId;
  idr.mesh.peers.${ingressId} = {
    names = ["git.example.com"];
    psk = {sopsFile = ./updates-ingress.enc.json; key = "psk"; generate.wireguard.psk = true;};
  };
  idr.envoy.gateways.outbound = {
    id = outboundId;
    psk = {sopsFile = ./updates-egress.enc.json; key = "psk"; generate.wireguard.psk = true;};
    egress = {
      listeners = [];
      forwardProxy.hostnames = ["registry.npmjs.org"];
    };
  };
  idr.renovate = {
    schedule = "daily";
    packages = [pkgs.nodejs];
    egress = "outbound";
    settings = {
      platform = "forgejo";
      endpoint = "https://git.example.com/";
      token = {sopsFile = ./updates.enc.json; key = "forgejo";};
      repositories = ["acme/shop"];
    };
  };
};

# In the ingress role
system.services.ingress = {
  imports = [
    top.self.nixosConfigurations.ci1.config.system.services.deps.idr.mesh.peers.${ingressId}.module
  ];
  idr.mesh.peers.${updatesId}.inbound.https = {proto = "tcp"; port = 443;};
};

# In the egress role on the existing forward proxy
system.services.egress.imports = [
  top.self.nixosConfigurations.ci1.config.system.services.deps.idr.envoy.gateways.outbound.module
];
```

Use Renovate's [self-hosted configuration](https://docs.renovatebot.com/self-hosted-configuration/)
in `settings` and `idr.renovate.package` for a compatible build.
To discover repositories, replace `repositories` with
`autodiscover = true;` and limit the selection with
`autodiscoverFilter = ["acme/*"];`. A repository list alone does not
limit discovery when both are set.

Renovate uses tools on its `PATH` (`binarySource = "global"`). Add the
package managers your lockfiles need to `packages` and grant access to
their registries and download hosts. Keep the job separate from deployment
keys and team input credentials. Only enable scripts and custom commands
for trusted repositories.

For a private package, supply a separate registry credential in a host
rule. This example scopes the token to npm.

```nix
# In the updates role
system.services.deps.idr.renovate.settings.hostRules = [{
  hostType = "npm";
  matchHost = "https://registry.npmjs.org/";
  token = {sopsFile = ./updates.enc.json; key = "npm";};
}];
```

For an internal registry, grant mesh access and set `allowInternal = true;`
on its host rule. Outside the mesh, omit the gateway, `egress` and mesh
settings, then join a [private network namespace](../network/README.md#place-a-service)
that can reach the forge and registries.

### Run and maintain

On the mesh the [active instance](../mesh/README.md#a-single-active-instance)
runs Renovate on election and on the `deps.timer` schedule, with up to five
minutes of jitter for scheduled runs. To add a standby, enable the same
role with the same mesh ID on another machine. No cache needs moving.

On the mesh, `deps.service` stays active between scans. For a manual scan,
run these commands on the active machine. Outside the mesh, use
`deps.service` in both commands.

```sh
systemctl start deps-scan.service
journalctl -u deps-scan.service
```

The journal records the repositories processed. With
[monitoring](../../docs/monitoring.md), each scan reports its result,
duration, CPU time and peak memory. The default alerts cover failures
and scans that take over 30 minutes or ten CPU minutes.

On first use, review and merge the **Configure Renovate** pull request
in repositories without configuration. The next scan uses the repository
settings. IDR sets `settings.force.automerge = false;` by default so
even repositories requesting automatic merges still need review.

To rotate a credential, create a replacement while the old one still
works, change the encrypted value and deploy. Verify a successful run
with the new credential before revoking the old one. A running scan
keeps the credentials it started with.
