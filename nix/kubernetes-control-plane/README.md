## Kubernetes control plane

The API server, controller manager and scheduler are separate services. Run
one of each on every control plane host. They keep no data on the host.
Cluster data lives in an [etcd cluster](../etcd/README.md#mesh-members) of
its own.

### Configure the hosts

Declare the [authorities](../kubernetes-pki/README.md#authorities) first and run
step-ca on the same hosts. It issues the certificates below. Then enable the same
role on each host. Only the advertised address differs. Each role declares its
services' mesh IDs in its [metadata](../../docs/mk-role.md#role-metadata), here
also the etcd cluster in the role `kube-etcd`.

```nix
# nix/role/control/flake-module.nix
idr.meta.roles.control.apiId = "aaaaaaaaaaaa";
idr.meta.roles.control.caId = "777777777777";

# nix/role/kube-etcd/flake-module.nix
idr.meta.roles.kube-etcd.etcdId = "bbbbbbbbbbbb";

# nix/role/workers/flake-module.nix
idr.meta.roles.workers.poolId = "222222222222";
```

```nix
# nix/role/control/nixos-module.nix
top: {config, lib, pkgs, ...}: let
  meta = top.self.idr.meta.roles.control;
  cfg = config.idr.roles.${meta.name};
  inherit (top.self.idr.meta.roles) kube-ca kube-etcd workers;
  inherit (top.inputs.idr.modules) nixos service;
  authority = name: top.config.idr.secrets.${name}.certificate;
  psk = key: {sopsFile = ./control.enc.json; inherit key; generate.wireguard.psk = true;};
  root = (authority "kube-${kube-ca.id}").caBundle;
  # What the API server's service asks for, also for the others in its network
  inherit (config.system.services."api-${meta.id}".idr.certificates.cluster) issue;
  api = client: {
    server = "https://[::1]:6443";
    tlsServerName = "${meta.apiId}.mesh";
    caFile = root;
    inherit client;
  };
  serviceRange = "10.96.0.0/16,fd44::/112";
in {
  key = toString ./nixos-module.nix;
  imports = with nixos; [certificates kubernetes-control-plane];
  options.idr.roles.${meta.name} = {
    enable = lib.mkEnableOption "the Kubernetes control plane";
    advertiseAddress = lib.mkOption {
      type = lib.types.str;
      description = "Address of this API server behind the kubernetes Service.";
    };
  };

  config = lib.mkIf cfg.enable {
    system.services = {
      "api-${meta.id}" = {
        imports = [service.kube-apiserver service.certificates];
        idr.certificates.cluster = {
          id = meta.caId;
          psk = psk "ca-peer";
          rootCertificate = root;
          issue = top.idr-lib.kubernetes.controlPlaneCertificates {
            meshId = meta.apiId;
            serviceAddresses = ["10.96.0.1"];
            kubeletUser = "blue:kubelet-caller";
          };
        };
        idr.mesh = {
          id = meta.apiId;
          peers.${kube-etcd.etcdId}.psk = psk "etcd-peer";
          peers.${workers.poolId} = {
            psk = {sopsFile = ./workers.enc.json; key = "api-peer"; generate.wireguard.psk = true;};
            inbound.api = {proto = "tcp"; port = 6443;};
          };
          rolling.enable = true;
          healthChecks.ready.exec = [
            "${pkgs.curl}/bin/curl" "--fail" "--silent" "--output" "/dev/null"
            "--cacert" "${root}"
            "--cert" issue.kubelet.cert.path "--key" issue.kubelet.certKey.path
            "--resolve" "${meta.apiId}.mesh:6443:[::1]"
            "https://${meta.apiId}.mesh:6443/readyz"
          ];
        };
        idr.kube-apiserver = {
          bindAddress = "::";
          inherit (cfg) advertiseAddress;
          serviceClusterIPRange = serviceRange;
          serving = issue.api;
          clientCAFile = root;
          nodeAuthorities = {
            client = (authority "kube-node-client-${meta.id}").caBundle;
            serving = (authority "kube-node-serving-${meta.id}").caBundle;
            grace = 300;
          };
          etcd.servers = ["http://${kube-etcd.etcdId}.mesh:2379"];
          etcd.existingVersion = null; # "1.36" when adopting a 1.36 cluster
          serviceAccount = {
            issuers = ["https://kubernetes.default.svc"];
            audiences = ["https://kubernetes.default.svc"];
            signingKey = (authority "kube-service-accounts-${meta.id}").caKey;
            keyFiles = [(authority "kube-service-accounts-${meta.id}").caBundle];
          };
          kubelet.client = issue.kubelet;
        };
      };
      "manager-${meta.id}" = {
        imports = [service.kube-controller-manager];
        idr.network.join = "api-${meta.id}";
        idr.kube-controller-manager = {
          api = api issue.manager;
          signers = {
            client = authority "kube-node-client-${meta.id}";
            serving = authority "kube-node-serving-${meta.id}";
          };
          flags = {
            allocate-node-cidrs = true;
            cluster-cidr = "10.61.0.0/16,fd63::/96";
            node-cidr-mask-size-ipv4 = 24;
            node-cidr-mask-size-ipv6 = 112;
            service-cluster-ip-range = serviceRange;
          };
        };
      };
      "scheduler-${meta.id}" = {
        imports = [service.kube-scheduler];
        idr.network.join = "api-${meta.id}";
        idr.kube-scheduler.api = api issue.scheduler;
      };
    };
  };
}
```

```nix
# In the first machine's configuration
idr.roles.${top.self.idr.meta.roles.control.name} = {
  enable = true;
  advertiseAddress = "10.200.0.1";
};
```

Clients reach a ready API server at `https://<id>.mesh:6443`, with the API's
mesh ID. The controller manager and scheduler use the API server of their own
host. One of each is active in the cluster, and another normally takes over
within half a minute when it stops.

- **Address ranges.** Keep the Pod, Service, machine and mesh ranges apart.
  They are hard to change later. The Pod range here has room for 256 workers.
- **Advertised addresses.** Give each API server an address of its own in the
  [API network](../kubernetes-api-network/README.md)'s `advertisements`
  range. No interface needs to have it. Use the same `port` on all API
  servers.
- **Serving certificate.** `controlPlaneCertificates` covers the mesh name and the
  names of the Service `kubernetes`. `serviceAddresses` takes the first address of
  the first Service range. Set `clusterDomain` if the cluster's DNS domain is not
  `cluster.local`.
- **Mesh grants.** Repeat the workers' entry in `peers` for the
  [registrar](../kubernetes-enrollment/README.md), the
  [drain controller](../kubernetes-drain/README.md), the
  [bootstrap service](../kubernetes-bootstrap/README.md), the
  [publisher](../kubernetes-state/README.md#apply-from-a-machine) and every
  other service that calls the API. Both sides of a connection name the same
  field of one SOPS file as their PSK.
- **etcd.** Grant its client port to the API's mesh ID alone. Access to etcd
  is access to every Secret in the cluster. If its endpoints use HTTPS, set
  `etcd.caFile` and, for client authentication, `etcd.client`. With etcd roles,
  include read and write access to `/idr/kubernetes/versions/` for the API
  servers. The version record stays with the cluster data in every snapshot.
- **Worker certificates.** With
  [`signers`](../kubernetes-pki/README.md#signing-and-approval), the cluster signs
  them. Set `nodeAuthorities` on every API server of the same mesh service
  to follow a [replacement](../kubernetes-pki/README.md#after-a-leak).
  The API servers reload worker client trust live. A change of the kubelet
  HTTPS bundle restarts them in mesh turns, including when the grace time
  ends. A single API server briefly interrupts API access at each restart.
  The controller manager in its namespace stops while its signers are
  outside the new bundles. It starts again when they match.

Declare the key that signs ServiceAccount tokens as an authority of its own,
beside the [others](../kubernetes-pki/README.md#authorities):

```nix
# nix/role/control/flake-module.nix, in idr.secrets. Here s is config.idr.secrets.
"kube-service-accounts-${meta.id}" = {
  sopsFile = ./authorities.enc.json;
  generate.ca = {commonName = "blue tokens"; crossCertificates = 0;};
};
"kube-service-accounts-next-${meta.id}".nextOf = s."kube-service-accounts-${meta.id}";
```

With `nextOf`, every API server accepts the next key before one signs with
it. Tokens in Pods are valid for a year, and the API servers accept a replaced
key for as long. With `flags.service-account-max-token-expiration` above a
year, they accept it for that time.

The API server authorizes by Node and RBAC rules and refuses anonymous
requests. Pass other native options in each service's `flags`, without the
leading dashes. A list repeats the flag, and a secret passes its file path.
`idr.kube-scheduler.settings` takes
[scheduler configuration](https://kubernetes.io/docs/reference/scheduling/config/).

### Metrics

On hosts with a [collector](../telemetry/README.md), add a monitoring
identity to the requests that step-ca handles for the API service.
The local gateway presents it to the control plane and kubelet. For the
three-server setup, add this module alongside the roles above and the
worker pool. Use the names of your own services and worker issuer.

```nix
top: {config, lib, ...}: let
  roles = top.self.idr.meta.roles;
  inherit (config.system.services."api-${roles.control.id}".idr.certificates.cluster) issue;
  root = top.config.idr.secrets."kube-${roles.kube-ca.id}".certificate.caBundle;
  workers = top.config.idr.secrets."kube-node-serving-${roles.control.id}".certificate.caBundle;
  scrape = serverName: caFile: port: path: {
    format = "prometheus";
    tcp = {
      inherit port path;
      tls = {
        inherit serverName caFile;
        client = {inherit (issue.monitor) cert certKey;};
      };
    };
  };
  control = port: scrape "${roles.control.apiId}.mesh" root port "/metrics";
  worker = scrape "*.${roles.workers.poolId}.mesh" workers 10250;
in {
  config = lib.mkIf config.idr.telemetry.collecting {
    system.services = {
      "api-${roles.control.id}".idr = {
        certificates.cluster.issue = {
          monitor.client = {
            commonName = "blue:monitor";
            organizations = ["system:monitoring"];
          };
          manager-https.domains = ["${roles.control.apiId}.mesh"];
          scheduler-https.domains = ["${roles.control.apiId}.mesh"];
        };
        telemetry.metrics.kubernetes = control 6443;
      };
      "manager-${roles.control.id}".idr = {
        kube-controller-manager.serving = issue.manager-https;
        telemetry.metrics.kubernetes = control 10257;
      };
      "scheduler-${roles.control.id}".idr = {
        kube-scheduler.serving = issue.scheduler-https;
        telemetry.metrics.kubernetes = control 10259;
      };
      "pool-${roles.workers.id}".services.kubelet.idr.telemetry.metrics = {
        kubernetes = worker "/metrics";
        resource = worker "/metrics/resource";
        cadvisor = worker "/metrics/cadvisor";
      };
    };
  };
}
```

The worker's generated name has one label before its pool's mesh name.
The scrape uses loopback in the worker namespace. On a worker-only host,
have the worker request its own monitoring certificate from step-ca.
Kubelet metrics cover Pod resource usage. Declare application metrics
separately.

### First deployment

[Start the cluster](../../docs/kubernetes.md#start-the-cluster) with etcd, the
control plane, [bootstrap](../kubernetes-bootstrap/README.md) and the
[workers](../kubernetes-node/README.md) together. Include the binding for
[kubelet access](../kubernetes-pki/README.md#api-server-access-to-kubelets) in
bootstrap's grants.

When bringing an existing database without a version record under IDR, set
`etcd.existingVersion` to the minor version that served it. Keep that version
for the first deployment to all API servers. Remove the setting on the next
change. An empty database needs no setting.

For `kubectl` on a trusted control plane host, have step-ca renew a dedicated
administrator certificate. Add the request beside the other certificates of
`api` in the role above. Keep the [emergency administrator's
certificate](../kubernetes-pki/README.md#administrator-access) available
independently of the hosts.

```nix
# In the api service, in its idr.certificates.cluster
issue =
  top.idr-lib.kubernetes.controlPlaneCertificates {
    # ... as above
  }
  // {
    admin.client = {
      commonName = "blue:local-admin";
      organizations = ["system:masters"];
    };
  };
```

```nix
# In config of the role above
environment.systemPackages = [pkgs.kubectl];
environment.etc."kubernetes/admin-${meta.id}".source =
  top.idr-lib.kubernetes.kubeconfigFile pkgs (api issue.admin);
```

```sh
nsenter --net=/run/idr-mesh-netns/api-<role-id>/namespace \
  kubectl --kubeconfig=/etc/kubernetes/admin-<role-id> get nodes
```

### Webhooks and aggregated APIs

Import the [API network](../kubernetes-api-network/README.md) so that API
servers can call webhooks and aggregated APIs in Pods. An aggregated API,
such as KubeVirt's, also needs an identity for the API server.

```nix
# In the api service
idr.kube-apiserver.flags = {
  requestheader-client-ca-file = root;
  requestheader-allowed-names = "blue:front-proxy";
  requestheader-username-headers = "X-Remote-User";
  requestheader-group-headers = "X-Remote-Group";
  requestheader-extra-headers-prefix = "X-Remote-Extra-";
  proxy-client-cert-file = issue.proxy.cert;
  proxy-client-key-file = issue.proxy.certKey;
};
```

Add `proxyUser = "blue:front-proxy";` to `controlPlaneCertificates` for this
certificate. Whoever has it can act as any user towards an aggregated API, so keep
`requestheader-allowed-names` and give the name to nothing else.

### Privileged infrastructure

[Ceph CSI](../kubernetes-ceph-csi/README.md) with `hostWorkers = true`, its
default, and [KubeVirt](../kubevirt/README.md) run privileged containers,
which the API server refuses by default. Allow them on every API server.

```nix
# In the api service
idr.kube-apiserver.flags.allow-privileged = true;
```

The switch applies to the whole cluster. First enforce the
[Pod Security level](https://kubernetes.io/docs/concepts/security/pod-security-admission/)
`restricted` or `baseline` on every ordinary namespace. Use `privileged` only
for infrastructure namespaces, and restrict who can create workloads in them
or change their labels.

### Change hosts and versions

To add a host, enable the role with an unused address of the
`advertisements` range. To retire one while another serves, disable the role
and deploy. If a host was lost, make sure it cannot return and give its
replacement the same advertised address. An absent server holds back a version
increase for an hour after its last report.
These services have no data to move. If the host also runs an etcd
member, [replace the member](../etcd/README.md#identical-vms) while the others
have a quorum.

With `rolling.enable`, API servers
[restart one at a time](../mesh/README.md#health-checks-and-rolling-restarts).

Deploy the three control plane programs together. Reboot hosts in any order.
If a release skips a minor, the new programs can act as older versions.
For example, on a move from 1.34 to 1.36 the API servers wait for their
peers to support 1.35, then restart in turns at 1.35 and again at 1.36.
Every step must start successfully. The controller managers and schedulers
follow the oldest API server behind their API URL.

To hold a version, set
[`flags.emulated-version`](https://kubernetes.io/docs/concepts/cluster-administration/compatibility-version/)
on the API servers. Remove the pin to continue. Use an intermediate release
when the new programs cannot emulate the required versions. A running
server refuses an unsupported jump before the switch or change of boot
default. A returning server outside the supported range stays stopped and
retries. Check `systemctl status <unit>-version` and the API server journal.
[Telemetry](../telemetry/README.md) reports repeated failures, long waits
and expensive version checks.

The [workers](../kubernetes-node/README.md#maintenance) can get the new version
in the same deployment. Each keeps its old kubelet until the last API server
runs the new version, and then drains in its turn. On the worker,
`systemctl status <worker>-version` shows which server holds it back. See the
[version skew policy](https://kubernetes.io/releases/version-skew-policy/).

### Rotate credentials

Certificates renew by themselves, and their authorities with
[`idr-update-certs`](../kubernetes-pki/README.md#authorities). It replaces the
ServiceAccount key with them. One deployment completes the replacement,
whichever API server it reaches first.

After a leak of the ServiceAccount key,
[replace it at once](../idr/certs/README.md#rotate-a-private-authority) and
deploy to all machines together:

```sh
idr-update-certs --force "kube-service-accounts-<role-id>"
```

The API servers then refuse tokens of the leaked key. Kubelets replace those
in Pods within an hour, and the
[enrollment service](../kubernetes-enrollment/README.md) those that kubelets
and Cilium agents got from the registrar within 40. Restart programs that
read their token only at startup, and issue again tokens that you made
yourself.

Keep `audiences` the same. To change the issuer, append the new one to
`issuers` and deploy, then move it to the front.

### Back up and restore

Schedule regular [snapshots of etcd](https://etcd.io/docs/v3.7/op-guide/recovery/)
and store them encrypted. They contain every Secret. Keep the repository
and an identity that can decrypt the authorities and ServiceAccount keys in
SOPS. For [mesh members](../etcd/README.md#mesh-members), preserve each
member's identity and record the names and peer URLs from `etcdctl member list`.

Stop the registrars, bootstrap, publishers and API servers on all machines
before replacing the database. Stop its members and restore each from
the same snapshot into a fresh directory. Use `--bump-revision` and
`--mark-compacted` as in etcd's guide for Kubernetes.

When restoring the same automatic mesh members, use the recorded names
and peer URLs and a fresh restore token. Keep `idr.etcd.clusterToken` and
the IDR enrollment files unchanged. Replace only `data/member` under each
member's data directory, matching the original owner and group.

Before starting the API servers, [fence workers that joined after the
snapshot](../kubernetes-enrollment/README.md#restore-the-registry).
