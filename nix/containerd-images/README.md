## Declarative container images

Ship container images with the NixOS configuration. Each deployment imports
them into [containerd](../containerd/README.md), so workloads can start
without a registry.

### Preload images on a worker

Declare each image under the reference that Pods use. Kubernetes uses
containerd's namespace `k8s.io`. This role adds an image built with Nix and
one from a registry to the worker `pool`.

```nix
# In the worker role
top: {pkgs, ...}: let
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
  system.services.pool.services.containerd.idr.containerd.images."k8s.io" = {
    "${report.imageName}:${report.imageTag}" = report;
    "${dns.imageName}:${dns.imageTag}" = dns;
  };
}
```

Any Docker or OCI archive for the machine's platform works. `imageDigest`
and `hash` can differ between architectures. Give every release a new
reference, since the import refuses to replace an image under an existing
one. The default tag of `buildImage` changes with the image.

In the Pod, set `image` to the declared reference and `imagePullPolicy` to
`Never`. Also preload the images of init containers and of everything the
cluster needs before its registry is reachable. The module supplies the
pause image.

Avoid preloading an image that the worker also pulls from a private registry
under another name. Kubelet can then require the registry's credentials for
the preloaded name too.

### Release and roll back

1. Deploy the new image next to the old one on every worker that can run the
   workload. The deployment waits for the import and fails if it fails.
2. Update the workload.
3. Remove the old declaration once you no longer need to roll back. Kubelet
   can then delete the unused image.

A NixOS rollback restores the images of that generation and leaves the
workload's manifests as they are. Roll back the workload while its images
are still declared. Plan disk space for every declared image in the Nix
store, in containerd's content store and as unpacked snapshots.

### Other runtimes

For a runtime of your own, import both modules and choose the containerd
namespace. Have the service that starts containers wait for the import. Here
`scheduler` is an existing service.

```nix
# In the role's NixOS module
top: {config, pkgs, ...}: let
  report = pkgs.dockerTools.buildImage {
    name = "idr.invalid/report";
    config.Entrypoint = ["${pkgs.hello}/bin/hello"];
  };
  ready = config.system.services.batch.idr.containerd.imagesReadyUnit;
in {
  system.services = {
    batch = {
      imports = with top.inputs.idr.modules.service; [containerd containerd-images];
      idr.containerd.images.jobs."${report.imageName}:${report.imageTag}" = report;
    };
    scheduler.systemd.service = {
      wants = [ready];
      after = [ready];
      serviceConfig.ExecStartPre = "${pkgs.systemd}/bin/systemctl is-active --quiet ${ready}";
    };
  };
}
```

Images outside `k8s.io` stay in containerd after you remove their
declaration. Delete them with `ctr images rm`. They are unpacked for
`overlayfs` unless you name another snapshotter in
`idr.containerd.imageSnapshotters.<namespace>`.

### Images for live migration

KubeVirt starts a migration target from the digest of the source's image.
For guest kernels and container disks, wrap the archive in `withRepoDigest`
on every worker that can run the guest. The image is then available under
both its tag and its digest.

```nix
# In the worker role
top: {pkgs, ...}: {
  system.services.pool.services.containerd.idr.containerd.images."k8s.io"."idr.invalid/guest:v1" =
    top.inputs.idr.containerdImages.withRepoDigest
    top.self.packages.${pkgs.stdenv.hostPlatform.system}.guest-image;
}
```

### Pull images from a registry

Workers refuse registry pulls until you allow a registry. Keep the
`_default` entry, which refuses all others.

```nix
# In the worker role
{
  environment.etc."containerd/pool/certs.d/_default/hosts.toml".text = ''
    server = "https://unused.invalid"
    capabilities = ["resolve"]
  '';
  environment.etc."containerd/pool/certs.d/images.example.com/hosts.toml".text = ''
    server = "https://images.example.com"
    capabilities = ["pull", "resolve"]
  '';
  system.services.pool.services.containerd.idr.containerd.settings.plugins."io.containerd.cri.v1.images".registry.config_path =
    "/etc/containerd/pool/certs.d";
}
```

Pulls leave through the worker's network, where NetworkPolicies of Pods do
not apply. Allow the registry and the hosts it uses for login and redirects
at the worker's [egress gateway](../envoy/README.md#gateways).

For a private registry, use `imagePullSecrets` or a kubelet credential
provider. For a client certificate, set `client` in `hosts.toml` to the paths
of the certificate and of a [secret](../secrets/README.md) with its key.

A runtime of your own can pull from every registry it reaches. Its
`hosts.toml` files go in `/etc/containerd/<service>/certs.d`.

### Share the Nix store with containers

The Nix snapshotter mounts an image's packages from the host's Nix store, so
they are stored only once. The image's metadata selects the host paths
to mount. **Enable it only where you trust everyone who supplies images or
creates Pods**, as well as the registries, caches and clients of the socket.
Keep other workloads on separate workers, and enforce that placement and the
allowed image sources at admission.

```nix
# In the worker role
top: {pkgs, ...}: {
  system.services.pool.services.containerd.idr.containerd.nixSnapshotter = {
    enable = true;
    images."k8s.io"."idr.invalid/report:r42" = top.inputs.idr.containerdImages.buildImage pkgs {
      config.Entrypoint = ["${pkgs.hello}/bin/hello"];
      copyToRoot = [pkgs.cacert];
    };
  };
}
```

`config` is the image's OCI configuration. The packages it refers to become
part of the image. `copyToRoot` links the files of further packages into the
root directory. Store paths stay protected from garbage collection while
containerd uses the image.

Ordinary images keep working on the same worker. If you configure runtime
handlers with another snapshotter, select one that uses `nix` through the
Pod's `runtimeClassName`. Native clients pass `--snapshotter nix` to
`ctr run`.

Keep the default `idr.containerd.package` for shared images. If you supply
your own, check that it resolves users and groups from the whole image,
including its store mounts.

### Deliver Nix images through a binary cache

With a signed cache, you can release images without deploying the workers.
Configure the cache once. Omit `netrcFile` for a public one.

```nix
# In the worker role
{config, ...}: {
  idr.secrets.cache-reader = {
    secrets.TOKEN = {sopsFile = ./cache.enc.json; key = "read-token";};
    template = "machine cache.example.com login cache password $TOKEN";
  };
  system.services.pool.services.containerd.idr.containerd.nixSnapshotter = {
    enable = true;
    cache = {
      url = "https://cache.example.com";
      publicKeys = ["cache.example.com-1:<base64 public key>"];
      netrcFile = config.idr.secrets.cache-reader;
    };
  };
}
```

Allow the worker to reach the cache at its egress gateway. Registry pulls
keep their own rules. Define the image as a package of the project:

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
before you disable it.

1. Drain the worker and keep new Pods and pulls away. Remove its Nix images
   from the configuration and deploy with the snapshotter still enabled.
2. In each containerd namespace, delete the unused images with
   `ctr -a /run/pool-containerd/containerd.sock -n k8s.io images rm --sync <reference>`.
3. Repeat `ctr -a /run/pool-containerd/containerd.sock -n k8s.io snapshots --snapshotter nix ls`
   until no snapshots are listed. Remove containers and leases that still
   hold some.
4. Deploy with `nixSnapshotter.enable = false`.
