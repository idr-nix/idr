## Kubernetes PKI

Kubernetes authenticates its components by certificate. The certificates come from
three places:

- [`idr-update-certs`](../idr/certs/README.md#certificate-authorities) makes
  the authorities and the administrator's certificate and keeps them in
  [SOPS](../secrets/README.md).
- [step-ca](../step-ca/README.md#services-certificates) issues to the
  [control plane](../kubernetes-control-plane/README.md) and the management
  services while they run.
- The controller manager signs for the [workers](../kubernetes-node/README.md).

### Authorities

| Authority | Signs | Its key is on |
| --- | --- | --- |
| `kube` | `kube-issuing` and the administrator | No machine |
| `kube-issuing` | Control plane and management services, through step-ca | The machines with step-ca |
| `kube-node-client` | Kubelets' client certificates | The control plane machines |
| `kube-node-serving` | Kubelets' HTTPS certificates | The control plane machines |

Whoever has one of the first three keys can get full access to the cluster. Run
step-ca on the control plane machines, which have that access anyway. Create a
role for `kube` with `idr-mk-role kube-ca` and enable it on no machine. Only the
members of its group can then decrypt the key. `kube` signs each new
`kube-issuing` and the administrator's certificate, so
[CI that renews them](../idr/certs/README.md#run-in-ci) is one of the members.

```nix
# nix/role/kube-ca/flake-module.nix
top: {config, lib, ...}: let
  meta = top.self.idr.meta.roles.kube-ca;
in {
  # ... generated metadata and module
  idr.secrets."kube-${meta.id}" = {
    sopsFile = ./kube.enc.json;
    generate.ca = {commonName = "blue"; crossCertificates = 4;};
  };
}
```

```nix
# nix/role/control/flake-module.nix
top: {config, lib, ...}: let
  meta = top.self.idr.meta.roles.control;
  s = config.idr.secrets;
  kube = s."kube-${top.self.idr.meta.roles.kube-ca.id}";
in {
  # ... generated metadata and module
  idr.secrets = {
    "kube-issuing-${meta.id}" = {
      sopsFile = ./authorities.enc.json;
      generate.ca = {issuer = kube; commonName = "blue services";};
    };
    "kube-node-client-${meta.id}" = {
      sopsFile = ./authorities.enc.json;
      generate.ca.commonName = "blue kubelet clients";
    };
    "kube-node-client-next-${meta.id}".nextOf = s."kube-node-client-${meta.id}";
    "kube-node-serving-${meta.id}" = {
      sopsFile = ./authorities.enc.json;
      generate.ca.commonName = "blue kubelets";
    };
    "kube-node-serving-next-${meta.id}".nextOf = s."kube-node-serving-${meta.id}";
    "kube-admin-${meta.id}" = {
      sopsFile = ./admin.enc.json;
      generate.certificate = {
        issuer = kube;
        usages = ["client"];
        commonName = "blue:admin";
        organizations = ["system:masters"];
      };
    };
  };
}
```

For routine key rotation, have [CI](../idr/certs/README.md#run-in-ci) run
[`idr-update-certs`](../idr/certs/README.md#issue-and-update) at least once a
month and deploy. It renews what is due and replaces each authority after 90
days. Deploy a [replacement](../idr/certs/README.md#rotate-a-private-authority)
to all machines within a day. Their order does not matter, and nothing else has
to be done. Kubelets get certificates of the new authority as their old ones
end. A worker that was away for longer enrolls again by itself. The machines
that issue certificates tell `idr-update-certs` how long these are valid, and
everyone trusts a replaced authority for so long.

In the Kubernetes guides, `root` is the file that every client of the cluster
trusts. A program that read it once, as one in a Pod that never reads its
`ca.crt` again, accepts the API servers through `crossCertificates`
replacements of `kube`, here for about a year:

```nix
root = top.config.idr.secrets."kube-${top.self.idr.meta.roles.kube-ca.id}".certificate.caBundle;
```

### Certificates of services

Run step-ca in the control plane role. It needs no database of its own for
these certificates, so each machine runs an independent one. The roles declare
the mesh IDs of their services in their
[metadata](../../docs/mk-role.md#role-metadata).

```nix
# nix/role/control/flake-module.nix
idr.meta.roles.control.apiId = "aaaaaaaaaaaa";
idr.meta.roles.control.caId = "777777777777";

# nix/role/workers/flake-module.nix
idr.meta.roles.workers.poolId = "222222222222";
```

```nix
# nix/role/control/nixos-module.nix, in config = lib.mkIf cfg.enable { ... }
system.services."ca-${meta.id}" = {
  imports = let
    inherit (top.self.idr.meta.roles) administration;
    certificates = service: service.idr.certificates.cluster.module;
    control = top.self.nixosConfigurations.control.config.system.services;
  in [
    top.inputs.idr.modules.service.step-ca
    (certificates config.system.services."api-${meta.id}")
    (certificates control."reg-${administration.id}")
    (certificates control."maintenance-${administration.id}")
    (certificates control."initialize-${administration.id}")
    (certificates control."publish-${administration.id}")
  ];
  idr.mesh.id = meta.caId;
  idr.dataDirs.default.path = "/persist/kube-ca-${meta.id}";
  idr.step-ca = {
    rootCertificate = top.config.idr.secrets."kube-${top.self.idr.meta.roles.kube-ca.id}".certificate.caBundle;
    key = top.config.idr.secrets."kube-issuing-${meta.id}";
  };
};
```

Each service declares in `idr.certificates.cluster` what it needs, as the guides
show. The common name of a client certificate is its Kubernetes user and each
organization is a group.

| Service | `issue` |
| --- | --- |
| API server, controller manager, scheduler | `idr-lib.kubernetes.controlPlaneCertificates`, in the [control plane guide](../kubernetes-control-plane/README.md#configure-the-hosts) |
| Registrar and approver | `https.domains`, `registrar.client.commonName = "blue:registrar"`, `approver.client.commonName = "blue:approver"` |
| Drain controller | `https.domains`, `drain.client.commonName = "blue:drain"` |
| Publisher | `publisher.client.commonName = "blue:publisher"` |
| Pod mesh controller | `pod-mesh.client.commonName = "blue:pod-mesh"` |
| Bootstrap | `bootstrap.client = {commonName = "blue:bootstrap"; organizations = ["system:masters"];}` |

Among these services only bootstrap gets an organization. The others have the grants that
[bootstrap](../kubernetes-bootstrap/README.md) installs. Reserve names that start
with `system:node:` for workers.

The services get certificates for 30 days and the next ones after 10, so step-ca
can be down for days. The API server, controller manager, scheduler, approver and
Pod mesh controller pick up renewed certificates while running. The registrar
and drain controller restart. Bootstrap runs again and the publisher reads its
certificate at its next run.

### Administrator access

Use [a local administrator certificate](../kubernetes-control-plane/README.md#first-deployment)
for routine access on a trusted control plane host. Step-ca renews it.
The separate `kube-admin` certificate works without step-ca and before any
grant exists. Keep it current with the same CI job as the authorities.
For another administrator, declare another certificate with a common name of its
own. The team can make one at any time, whatever happens to the cluster, as the
key of `kube` is in SOPS.

For emergency edits in a [managed namespace](../kubernetes-state/README.md),
list the dedicated administrator's common name in that namespace's `writers`.
Keep this certificate for emergencies. The next deployment can undo manual
edits, so record lasting changes in the declaration too.

### Worker certificates

A worker needs a client certificate for the API and an HTTPS certificate for
its kubelet. Choose how it gets them.

| Method | Use it for | What you declare |
| --- | --- | --- |
| [Registrar](../kubernetes-enrollment/README.md) | Pools of identical machines with generated names | Nothing per worker |
| [Declared workers](#signing-and-approval) | Named workers | A bootstrap certificate and a Cilium certificate per worker, plus an HTTPS certificate on the mesh transport |
| [Preissued](#preissued-certificates) | Clusters without node authorities | Both certificates and a Cilium certificate per worker |

A cluster can combine them. Keep the names and addresses of declared and
preissued workers outside the registrar's pools.

### Signing and approval

For the registrar and for declared workers, give the controller manager the
node authorities. No other service needs their keys. The workers get their
public bundles, to enroll again when one is replaced after a leak. With
`nextOf`, as [declared above](#authorities), the bundles list each authority's
replacement in advance, so API servers and workers accept its certificates
whichever machine a deployment reaches first.

```nix
# nix/role/control/nixos-module.nix, in the manager service, as in the
# control plane guide
idr.kube-controller-manager.signers = {
  client = top.config.idr.secrets."kube-node-client-${meta.id}".certificate;
  serving = top.config.idr.secrets."kube-node-serving-${meta.id}".certificate;
};

# nix/role/workers/nixos-module.nix, in the pool service, as in the worker guide
idr.kubernetes-node.issuers = let
  inherit (top.self.idr.meta.roles) control;
in {
  client = top.config.idr.secrets."kube-node-client-${control.id}".certificate.caBundle;
  serving = top.config.idr.secrets."kube-node-serving-${control.id}".certificate.caBundle;
};
```

Certificates last 90 days, and the cluster cannot revoke them. A shorter
`flags.cluster-signing-duration`, such as `"720h"`, limits how long the
certificate of a removed worker stays valid.

Kubernetes leaves the approval of kubelet HTTPS certificates to you. The
approver compares each request with the workers that you declare. The
[enrollment guide](../kubernetes-enrollment/README.md#configure-the-cluster)
shows it with a registrar. For declared workers, list their addresses. A cluster
with both has one approver, with `nodes` beside `enrollment`.

```nix
# nix/role/control/nixos-module.nix, in config = lib.mkIf cfg.enable { ... }
# Add approver.client.commonName = "blue:approver" to what the API server's
# service asks for.
system.services."approve-${meta.id}" = {
  imports = [top.inputs.idr.modules.service.kubelet-serving-approver];
  idr.network.join = "api-${meta.id}";
  idr.kubelet-serving-approver = {
    nodes."east.${top.self.idr.meta.roles.workers.poolId}.mesh".nodeIPs = ["192.0.2.10"];
    users = ["blue:approver"];
    api = {
      server = "https://[::1]:6443";
      tlsServerName = "${meta.apiId}.mesh";
      caFile = top.config.idr.secrets."kube-${top.self.idr.meta.roles.kube-ca.id}".certificate.caBundle;
      client = config.system.services."api-${meta.id}".idr.certificates.cluster.issue.approver;
    };
  };
};
```

```nix
# nix/role/administration/nixos-module.nix, in the initialize service,
# in its grants, in place of the approver of the enrollment guide
idr.kubernetes-bootstrap.grants = let
  control = top.self.nixosConfigurations.control.config.system.services;
  approver = control."approve-${top.self.idr.meta.roles.control.id}".idr.kubelet-serving-approver;
in
  top.idr-lib.kubernetes.enrollmentBindings (lib.attrNames approver.nodes)
  ++ approver.resources;
```

Declare each worker's bootstrap certificate in the role `kube-ca`, with the common
name `system:node:<node name>` and no organization. Give each worker a file of its
own there, which of all machines only that worker can then decrypt. With a file of
the worker role, each of its machines could act as any other. The
[worker guide](../kubernetes-node/README.md#preissued-credentials) shows where it
goes, with the client certificate of the worker's Cilium agent.

```nix
# nix/role/kube-ca/flake-module.nix
idr.secrets."kube-east-${meta.id}" = {
  sopsFile = ./east.enc.json;
  generate.certificate = {
    issuer = config.idr.secrets."kube-${meta.id}";
    usages = ["client"];
    commonName = "system:node:east.${top.self.idr.meta.roles.workers.poolId}.mesh";
  };
};
```

It only lets the kubelet request certificates for that name. `idr-update-certs`
keeps it valid, as the worker needs it again after a long absence.

The approver matches the exact set of names and addresses. A worker on the
mesh transport has an address that can change. Give it a preissued `serving`
certificate with its Node name in `subjectAltNames.dns` and the issuer
`kube-node-serving-<role-id>`. Leave it out of `nodes` and add its
name to the list for `enrollmentBindings`.

Before you give a declared name or address to another worker, remove the old
entry, fence the old machine and wait until its certificates have expired.
To change the approver's user, list both names in `users` until every replica
uses the new certificate.

### API server access to kubelets

For logs and `kubectl exec`, the API server connects to the worker's kubelet.

- The API server connects to the Node name, so each kubelet certificate
  needs that name as a DNS SAN. IDR's API server sets
  `--kubelet-preferred-address-types=Hostname`. Set it on API servers that
  you run in another way.
- The worker's `clientCAFile` trusts the issuer of the API server's
  `kubelet.client` certificate.
- The worker's mesh service grants the API's mesh ID the kubelet port, TCP
  10250 by default.
- RBAC allows the certificate's user to use the kubelet API. Add this
  binding to the bootstrap service.

```nix
# nix/role/administration/nixos-module.nix, in the initialize service,
# appended to its grants
idr.kubernetes-bootstrap.grants = [{
  apiVersion = "rbac.authorization.k8s.io/v1";
  kind = "ClusterRoleBinding";
  metadata.name = "blue:kubelet-caller";
  roleRef = {
    apiGroup = "rbac.authorization.k8s.io";
    kind = "ClusterRole";
    name = "system:kubelet-api-admin";
  };
  subjects = [{
    apiGroup = "rbac.authorization.k8s.io";
    kind = "User";
    name = "blue:kubelet-caller";
  }];
}];
```

### Preissued certificates

A cluster without `signers` needs no node authorities. Declare for each worker in
`idr.secrets`, with the issuer `kube-<role-id>` and in a
[file of its own](#signing-and-approval):

- a client certificate with the common name `system:node:<node name>` and
  the organization `system:nodes`
- an HTTPS certificate with the Node name in `subjectAltNames.dns`
- a client certificate for its Cilium agent, with a user of its own

In this cluster, set both `clientCAFile` and `kubelet.caFile` of the API
servers to the `caBundle` of `kube`. When other workers use the node
authorities, keep the [control plane guide's](../kubernetes-control-plane/README.md#configure-the-hosts)
bundles and issue the HTTPS certificate with the issuer
`kube-node-serving-<role-id>` so that `kubectl logs` and `exec` work.

The [worker guide](../kubernetes-node/README.md#preissued-credentials) shows
where they go.

### After a leak

A leaked key of `kube` or `kube-issuing` can make certificates for any user.
[Replace it at once](../idr/certs/README.md#rotate-a-private-authority) and
deploy to all machines together. For a leak of `kube-issuing`, replace `kube`,
which signs it. A leaked key of a node authority is replaced by its own name.

```sh
idr-update-certs --force "kube-<role-id>"
```

For a worker authority, the [API servers](../kubernetes-control-plane/README.md)
with `nodeAuthorities` follow the latest declaration on their mesh service.
Workers peered directly with it follow the same bundles and enroll again.
The old authority stays trusted for `grace` seconds, five minutes by default.
Anyone with its key keeps access during that time. Set `grace = 0` for an
immediate cutoff. Workers can then lose API access until they enroll again.
Rolling a control plane machine back can restore old trust across the cluster.

Deploy every machine even when it followed the replacement. A machine that
starts while the mesh is unavailable can still use its deployed bundles.
Without shared authorities, or when replacing `kube`, machines on opposite
sides of the change can refuse each other's certificates until deployment
finishes. The services get new certificates with the deployment.
[Bootstrap](../kubernetes-bootstrap/README.md#the-administration-role) removes
the leaked authority from what aggregated APIs, such as KubeVirt's, trust.

### Use the API in your own service

`top.idr-lib.kubernetes` has the option type and kubeconfig that IDR's
modules use. This service takes an API connection as an option.

```nix
top: {config, lib, systemdPackage, ...}: let
  pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
  k = top.idr-lib.kubernetes;
  api = config.idr.example.api;
  secrets = k.apiSecrets api;
in {
  options.idr.example.api = lib.mkOption {
    type = k.types.api;
    description = "API connection of this service.";
  };
  config = {
    idr.secrets-used = secrets;
    idr.secrets-restarts = lib.unique (map (s: s.restartTarget) secrets);
    systemd.service.serviceConfig.SupplementaryGroups = map (s: s.group) secrets;
    systemd.service.environment.KUBECONFIG = toString (k.kubeconfigFile pkgs api);
  };
}
```

The role sets `server`, `caFile` and either `client` or `tokenFile`, as for
the approver above. Give the service a user of its own and only the
permissions it needs. Leave out `secrets-restarts` if the program reads the
files again, as Kubernetes' Go client does.
