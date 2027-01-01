## Declarative container images

Ship container images with the NixOS configuration. The import runs when
[containerd](../containerd/README.md) starts and when you change the
declaration, so workloads can start without a registry.
[Kubernetes workers](../kubernetes-node/README.md) include this module.

### Preload images on a worker

Declare each image under the reference that Pods use. Kubernetes uses
containerd's namespace `k8s.io`. This role adds an image built with Nix and
one from a registry to the worker `pool`.

```nix
# In the pool service of the workers role, whose module takes pkgs as an argument
services.containerd.idr.containerd.images."k8s.io" = let
  report = pkgs.dockerTools.buildImage {
    name = "idr.invalid/report";
    config.Entrypoint = ["${pkgs.hello}/bin/hello"];
  };
  dns = pkgs.dockerTools.pullImage {
    imageName = "registry.example.com/dns";
    imageDigest = "sha256:<manifest digest>";
    hash = "<Nix hash of the archive>";
    finalImageTag = "v1.12.0";
  };
in {
  "${report.imageName}:${report.imageTag}" = report;
  "${dns.imageName}:${dns.imageTag}" = dns;
};
```

Any Docker or OCI archive for the machine's platform works. `imageDigest`
and `hash` can differ between architectures. Give every release a new
reference. Running Pods do not notice a new image under an existing one. The
default tag of `buildImage` changes with the image.

In the Pod, set `image` to the declared reference and `imagePullPolicy` to
`Never`. Also preload the images of init containers and of everything the
cluster needs before its registry is reachable. The module supplies the
pause image.

If a Pod pulls another image under a declared name, the next import
restores the declared image. Avoid preloading an image that the worker
also pulls from a private registry under another name. Kubelet can then
require the registry's credentials for the preloaded name too.

### Release and roll back

Release applications from a [registry](#pull-images-from-a-registry) or a
[binary cache](#deliver-nix-images-through-a-binary-cache), which need no
deployment of the workers. Preload the images that the cluster needs before
these are reachable.

A preloaded release takes one deployment of all machines:

1. Declare the new image next to the old one on every worker that can run
   the workload, and change the workload to the new reference. Set
   `maxUnavailable: 0` in its Deployment's rolling update, so that the old
   Pods serve until the new ones run.
2. Deploy. A worker's deployment waits for the import and fails if it fails.
   Give its
   [activation timeout](../../docs/deployment.md#connection-settings-and-timeouts)
   time for large images. Kubelet retries the new Pods until their worker
   has the image.
3. Remove the old declaration in a later release, once you no longer need to
   roll back. Kubelet can then delete the unused image.

A publisher that [waits](../kubernetes-state/README.md#wait-and-roll-back) for
the rollout leaves it in place until the workers have the image and finishes
it in the background. For a release that also changes a credential, the
publisher needs the former value as well. Declare it with
[`previousOf`](../secrets/README.md#keep-the-previous-value-during-rotation)
from the start, as in the [example](../kubernetes-state/README.md).

A NixOS rollback restores the images of that generation and leaves the
workload's manifests as they are. Roll back the workload while its images
are still declared. Plan disk space for every declared image in the Nix
store, in containerd's content store and as unpacked snapshots.

The images unit's journal lists the images, the waits for CRI and the cost
of each run. With [telemetry](../telemetry/README.md), an alert reports an
import that takes over three minutes or uses over a minute of CPU in the
importer and its clients.

### Other runtimes

For a runtime of your own, import both modules and choose the containerd
namespace. Have the service that starts containers wait for the import. Here
`scheduler` is an existing service.

```nix
# In the batch role
top: {config, lib, pkgs, ...}: let
  meta = top.self.idr.meta.roles.batch;
  cfg = config.idr.roles.${meta.name};
  report = pkgs.dockerTools.buildImage {
    name = "idr.invalid/report";
    config.Entrypoint = ["${pkgs.hello}/bin/hello"];
  };
  ready = config.system.services."batch-${meta.id}".idr.containerd.imagesReadyUnit;
in {
  # ... generated role declarations

  config = lib.mkIf cfg.enable {
    system.services = {
      "batch-${meta.id}" = {
        imports = with top.inputs.idr.modules.service; [containerd containerd-images];
        idr.containerd.images.jobs."${report.imageName}:${report.imageTag}" = report;
      };
      "scheduler-${meta.id}" = {
        # ... its process
        systemd.service = {
          wants = [ready];
          after = [ready];
          serviceConfig.ExecStartPre = "${pkgs.systemd}/bin/systemctl is-active --quiet ${ready}";
        };
      };
    };
  };
}
```

In a native namespace, the deployment that removes an image's declaration
also deletes the image from containerd. Containers created from it keep
running. To unpack a namespace's images for another snapshotter than the
default, set `idr.containerd.imageSnapshotters.<namespace>`.

### Images for live migration

KubeVirt starts a migration target from the digest of the source's image.
For guest kernels and container disks, wrap the archive in `withRepoDigest`
on every worker that can run the guest. The image is then available under
both its tag and its digest. Keep one repository digest per image ID for
these images. CRI reports the first digest for the whole ID, even for a
container started by tag.

```nix
# In the pool service, in services.containerd.idr.containerd.images."k8s.io".
# The workers role's module takes pkgs as an argument.
"idr.invalid/guest:v1" =
  top.inputs.idr.containerdImages.withRepoDigest
  top.self.packages.${pkgs.stdenv.hostPlatform.system}.guest-image;
```

### Pull images from a registry

Workers refuse registry pulls until you allow a registry. Declare it in
`registries`, in the form of containerd's
[`hosts.toml`](https://github.com/containerd/containerd/blob/main/docs/hosts.md).
Other registries stay refused.

```nix
# In the pool service of the workers role
services.containerd.idr.containerd.registries."images.example.com" = {
  server = "https://images.example.com";
  capabilities = ["pull" "resolve"];
};
```

Pulls leave through the worker's network, where NetworkPolicies of Pods do
not apply. Allow the registry and the hosts it uses for login and redirects
at the worker's [egress gateway](../envoy/README.md#gateways).

For a private registry, use `imagePullSecrets` or a kubelet credential
provider. For a client certificate, set `client = [[<certificate path> <key>]]`,
where the key is a [secret](../secrets/README.md).

In a runtime of your own, CRI pulls from every registry it reaches unless
you set `allowUndeclaredRegistries = false`, which the
[Nix snapshotter](#share-the-nix-store-with-containers) sets by default.

### Share the Nix store with containers

The Nix snapshotter mounts an image's packages from the host's Nix store, so
they are stored only once. The image's metadata selects the host paths
to mount. **Enable it only where you trust everyone who supplies images or
creates Pods**, as well as the registries, caches and clients of the socket.
Keep other workloads on separate workers, and enforce that placement and the
allowed image sources at admission.

```nix
# In the pool service of the workers role, whose module takes pkgs as an argument
services.containerd.idr.containerd.nixSnapshotter = let
  report = top.inputs.idr.containerdImages.buildImage pkgs {
    config.Entrypoint = ["${pkgs.hello}/bin/hello"];
    copyToRoot = [pkgs.cacert];
  };
in {
  enable = true;
  images."k8s.io"."idr.invalid/report:${report.imageTag}" = report;
};
```

`config` is the image's OCI configuration. The packages it refers to become
part of the image. `copyToRoot` links the files of further packages into the
root directory. `imageTag` changes with the image. Store paths stay protected
from garbage collection while containerd uses the image.

Ordinary images keep working on the same worker. If you configure runtime
handlers with another snapshotter, select one that uses `nix` through the
Pod's `runtimeClassName`. Native clients pass `--snapshotter nix` to
`ctr run`.

Keep the default `idr.containerd.package` for shared images. If you supply
your own, check that it resolves users and groups from the whole image,
including its store mounts.

Pods with their own user namespace can use the shared store with either
worker isolation. Use a file system that Linux can ID-map for `/nix/store`,
such as ext4. An overlay store does not work for these Pods.

With `isolation = "host"`, keep every handler that uses `nix` on
`io.containerd.runc.v2` without a `runtime_path`. Give other shims their
own snapshotter, such as `overlayfs`. If any handler using `nix` has a
custom shim, only Pods that share the host's users can run shared-store
images on this worker. For ordinary images on `nix`, containerd then copies
the files for each Pod's range of user IDs.

### Deliver Nix images through a binary cache

With a signed cache, you can release images without deploying the workers.
Configure the cache once. Trust its signers to supply paths for the machine's
Nix store. Other users can read paths that the worker adds. They do not get
the worker's permission to add signed paths.

For a private [niks3 cache](../niks3/README.md#who-may-read-and-write), give
the worker a [machine token](../oidc-tokens/README.md#a-machines-token).
Register the client with the audience `cache` and let it read only. Omit
`public = true` from the cache role. Keep niks3's API token off the worker,
since it can upload and delete too.

```nix
# In the cache service of the cache role, alongside the rules for publishers
idr.niks3.oidc.providers.team = {
  issuer = "https://auth.example.com";
  jwks_url = "https://auth.example.com/jwks.json";
  audience = "cache";
  rules = [{bound_claims.client_id = ["pool-reader"]; scopes = ["read"];}];
};
```

```nix
# In the `let` of the workers role
inherit (config.idr.oidc-tokens."reader-${meta.id}".files) netrc;

# In the workers role
imports = [top.inputs.idr.modules.nixos.oidc-tokens];
idr.oidc-tokens."reader-${meta.id}" = {
  issuer = "https://auth.example.com";
  clientId = "pool-reader";
  clientSecret = {sopsFile = ./cache.enc.json; key = "reader-client-secret";};
  files.netrc.template = "machine cache.example.com login pool-reader password $ACCESS_TOKEN";
};

# In the pool service
services.containerd.idr.containerd.nixSnapshotter = {
  enable = true;
  cache = {
    url = "https://cache.example.com";
    publicKeys = ["cache.example.com-1:<base64 public key>"];
    netrcFile = netrc;
  };
};
```

Allow the worker to reach the cache at its egress gateway and the machine
to reach the issuer. IDR renews the token automatically. Each fetch reads
the current file. For a public cache omit the token and `netrcFile`.

To rotate a signing key, add the new key alongside the old one on the cache
and the workers. Deploy together in any order. Once every worker trusts
the new key and no release or rollback needs paths signed only by the old
key, remove the old key from both sides and deploy again.

Registry pulls keep their own rules. Define the image as a package of the
project.

```nix
# flake-module.nix
top: {...}: {
  perSystem = {pkgs, ...}: {
    packages.report-image = top.inputs.idr.containerdImages.buildImage pkgs {
      config.Entrypoint = ["${pkgs.hello}/bin/hello"];
    };
  };
}
```

In CI, upload it to [niks3](../niks3/README.md) and pin it, so that the
cache's garbage collection keeps it. The rule for the CI token needs the
`write` scope and a pattern for these names in `pins`.

```sh
export NIKS3_SERVER_URL=https://cache.example.com
export NIKS3_AUTH_TOKEN_FILE=/run/credentials/ci/token
image=$(nix build --no-link --print-out-paths .#report-image)
niks3 push "$image"
niks3 pins create report-x86_64-linux-r42 "$image"
```

Then set the Pod's `image` to the output of
`nix eval --raw .#report-image.image`, with `imagePullPolicy` set to
`IfNotPresent`, and apply the workload. Use one pin per release and platform.
Keep it while a new worker or a rollback may need the image, then remove it
with `niks3 pins delete`.

Continue to preload the images that the cluster needs to start.

### Disable the Nix snapshotter

Containerd keeps snapshots that depend on the snapshotter. Remove them
before you disable it. Run `ctr` as root. The
[containerd guide](../containerd/README.md#configure-a-runtime) shows how to
install it.

1. Drain the worker and keep new Pods and pulls away. Remove its Nix images
   from the configuration and deploy with the snapshotter still enabled.
2. Delete the unused images of `k8s.io` with
   `ctr -a /run/pool-<role-id>-containerd/containerd.sock -n k8s.io images rm --sync <reference>`.
   The deployment has deleted those of native namespaces.
3. Repeat `ctr -a /run/pool-<role-id>-containerd/containerd.sock -n k8s.io snapshots --snapshotter nix ls`
   until no snapshots are listed. Remove containers and leases that still
   hold some.
4. Deploy with `nixSnapshotter.enable = false`.
