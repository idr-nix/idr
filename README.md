# IDR

IDR (Infrastructure Done Right) is a NixOS-based infrastructure framework that aims to provide a unified, reproducible, and secure foundation for managing servers and services - from initial setup to ongoing operations.  
The name reflects an opinionated but pragmatic approach to infrastructure, not a claim to be the one true way.

## Getting started

### Prerequisites

Mandatory (must already be installed on your system):
- [Git](https://git-scm.com/) - used to fetch the repository and manage changes
- [Nix](https://nixos.org/download/) with [flakes](https://nixos.wiki/wiki/Flakes) enabled - required to evaluate and use this project  
  For Debian, RPM-based, and pacman-based systems, the community installers at [nix-community.github.io/nix-installers](https://nix-community.github.io/nix-installers/) are worth considering.
  On macOS, consider [Determinate Nix](https://determinate.systems/solutions/nix-for-macos/).

Recommended but optional:
- [direnv](https://direnv.net/) - should already be installed and [configured with shell hooks](https://direnv.net/docs/hook.html) so the development environment loads automatically when entering the project directory

Without direnv, enter the project's development shell with `nix develop` before running IDR commands, or use `nix develop -c ...`.

### New flake

If your project does not have a flake yet:
```bash
nix run "git+https://github.com/idr-nix/idr" -- idr-mk-project path/to/project
```

Enter the generated project:
```sh
cd path/to/project
```

If you use direnv, allow the generated development environment:
```sh
direnv allow
```

### Existing flake

Integrate with flake parts: https://flake.parts/getting-started.html#existing-flake

Add or merge these entries into the existing `inputs` set.
```nix
idr = {
  url = "git+https://github.com/idr-nix/idr?shallow=1";
  inputs = {
    nixpkgs.follows = "nixpkgs";
    nixpkgs-unstable.follows = "nixpkgs-unstable";
    systems.follows = "systems";
    team.follows = "team";
  };
};
team = {
  url = "file+file:///dev/null";
  flake = false;
};
nixpkgs.url = "git+https://github.com/NixOS/nixpkgs?shallow=1&ref=nixos-26.11";
nixpkgs-unstable.url = "git+https://github.com/NixOS/nixpkgs?shallow=1&ref=nixos-unstable";
flake-parts.url = "git+https://github.com/hercules-ci/flake-parts?shallow=1";
systems.url = "git+https://github.com/nix-systems/default?shallow=1";
```

Prefix the existing `mkFlake` callback argument pattern with `top @`. Keep every argument already present in that pattern:
```nix
inputs.flake-parts.lib.mkFlake {inherit inputs;} (top @ {
  # Keep every existing callback argument here.
  ...
}: let
  flakeModules = inputs.idr.lib.importFlakeModules ./nix top;
in {
  idr.projectName = "my-project";
  flake.modules.flake = flakeModules;
  imports =
    [] # Replace with the existing imports list, if any.
    ++ (inputs.nixpkgs.lib.attrValues flakeModules)
    ++ [inputs.idr.modules.flake.idr];

  # Keep the existing mkFlake configuration here.
});
```

IDR also defines `packages.default`; an existing definition may cause a duplicate-definition error.

If you use direnv and the project already has an `.envrc`, ensure it activates the flake development environment. For example, add:
```sh
use flake .
```

`idr-mk-project` preserves existing `.envrc` and `.env` files. The development shell sources `.env` as Bash.

and run `nix run "git+https://github.com/idr-nix/idr" -- idr-mk-project .`

## Next steps

- [concepts](./docs/concepts.md)
- [team-input](./docs/team-input.md)
- [idr-mk-machine](./docs/mk-machine.md)
- [Installation (idr-anywhere)](./docs/installation.md)
- [Disk images (idr-mk-images)](./docs/mk-images.md)
- [Disk unlocking (idr-unlock-disks)](./docs/unlock-disks.md)
- [Automatic disk unlocking](./nix/disk-unlock/README.md)
- [Deployment](./docs/deployment.md)
- [Key rotation](./docs/key-rotation.md)
- [Certificates](./nix/idr/certs/README.md)
- [Backups](./nix/backup/README.md)
- [Local VMs](./docs/local-vms.md)
- [Lab VMs](./docs/lab-vms.md)
- [microVMs](./docs/microvm.md)
- [Local networking and workspaces](./docs/local-networking.md)
- [Development services](./docs/development-services.md)
- [Private groups](./nix/private-groups/README.md)
- [Runtime secrets](./nix/secrets/README.md)
- [Service environments](./nix/systemd/README.md)
- [OIDC tokens](./nix/oidc-tokens/README.md)
- [Service ports](./docs/ports.md)
- [Generated project files](./docs/generated-files.md)
- [Packages (idr-update-packages)](./docs/packages.md)
- [Server presets and containers](./nix/preset/README.md)
- [Documentation tools](./docs/documentation.md)
- [idr-mk-role](./docs/mk-role.md)
- [idr-mk-module](./docs/mk-module.md)
- [LDAP](./nix/ldap/README.md)
- [Machine connectivity](./nix/connectivity/README.md)
  - [LAN discovery](./nix/connectivity/lan/README.md)
  - [Connectivity server](./nix/connectivity/server/README.md)
- [etcd](./nix/etcd/README.md)
  - [Clients of a host member](./nix/etcd/admission/README.md)
  - [etcd gRPC proxy](./nix/etcd/etcd-proxy/README.md)
- [Service mesh](./nix/mesh/README.md)
  - [Mesh operations](./docs/mesh-operations.md)
- [Envoy](./nix/envoy/README.md)
- [GOST SOCKS5 adapter](./nix/gost/README.md)
- [Nginx](./nix/nginx/README.md)
- [Network namespaces](./nix/network/README.md)
- [PowerDNS Authoritative Server](./nix/pdns/README.md)
- [ACME DNS challenges](./nix/acme-dns/README.md)
- [PowerDNS Recursor](./nix/pdns-recursor/README.md)
- [dnsdist](./nix/dnsdist/README.md)
- [Time synchronization](./nix/time/README.md)
- [PCI device assignments](./nix/pci/README.md)
- [Kubernetes on IDR](./docs/kubernetes.md)
- [containerd](./nix/containerd/README.md)
- [Declarative container images](./nix/containerd-images/README.md)
- [Kubernetes PKI](./nix/kubernetes-pki/README.md)
- [Kubelet](./nix/kubelet/README.md)
- [Cilium agent](./nix/cilium/README.md)
- [Kubernetes state](./nix/kubernetes-state/README.md)
- [Kubernetes worker enrollment](./nix/kubernetes-enrollment/README.md)
- [Kubernetes bootstrap](./nix/kubernetes-bootstrap/README.md)
- [Kubernetes worker drains](./nix/kubernetes-drain/README.md)
- [Kubernetes worker](./nix/kubernetes-node/README.md)
- [Kubernetes Pods on the mesh](./nix/kubernetes-pod-mesh/README.md)
- [Worker setup for Pods on the mesh](./nix/kubernetes-pod-mesh/worker/README.md)
- [Kubernetes control plane](./nix/kubernetes-control-plane/README.md)
- [Kubernetes API network](./nix/kubernetes-api-network/README.md)
- [Kubernetes add-ons](./nix/kubernetes-addons/README.md)
- [Ceph CSI](./nix/kubernetes-ceph-csi/README.md)
- [KubeVirt](./nix/kubevirt/README.md)
- [Nix daemons of services](./nix/nix-daemon/README.md)
- [agentgateway](./nix/agentgateway/README.md)
- [Authelia](./nix/authelia/README.md)
- [Dex](./nix/dex/README.md)
- [Vaultwarden](./nix/vaultwarden/README.md)
- [niks3 binary caches](./nix/niks3/README.md)
- [Coraza HTTP inspection](./nix/coraza/README.md)
- [IPsec gateways](./nix/ipsec/README.md)
- [SIP gateways](./nix/sip/README.md)
- [LiveKit](./nix/livekit/README.md)
- [LiveKit SIP](./nix/livekit-sip/README.md)
- [LiveKit SIP resources](./nix/livekit-sip-resources/README.md)
- [LiveKit Egress](./nix/livekit-egress/README.md)
- [LiveKit Ingress](./nix/livekit-ingress/README.md)
- [Jellyfin](./nix/jellyfin/README.md)
- [TURN and STUN gateways](./nix/coturn/README.md)
- [Matrix with Continuwuity](./nix/continuwuity/README.md)
- [Element Web](./nix/element-web/README.md)
- [Telegram bridge for Matrix](./nix/mautrix-telegram/README.md)
- [Mail gateways](./nix/kumomta/README.md)
- [MTA-STS policies](./nix/mta-sts/README.md)
- [Rspamd](./nix/rspamd/README.md)
- [ClamAV](./nix/clamav/README.md)
- [ClamAV signature mirror](./nix/clamav-mirror/README.md)
- [listmonk](./nix/listmonk/README.md)
- [ntfy notifications](./nix/ntfy/README.md)
- [Ceph](./nix/ceph/README.md)
- [RustFS](./nix/rustfs/README.md)
- [imgproxy](./nix/imgproxy/README.md)
- [nix-grpc-store](./nix/nix-grpc-store/README.md)
- [Forgejo](./nix/forgejo/README.md)
- [Forgejo Runner](./nix/forgejo-runner/README.md)
- [Forgejo Runner cache](./nix/forgejo-runner-cache/README.md)
- [Renovate](./nix/renovate/README.md)
- [SonarQube Community Build](./nix/sonarqube/README.md)
- [MongoDB](./nix/mongodb/README.md)
- [DocumentDB](./nix/documentdb/README.md)
- [PostgreSQL](./nix/postgresql/README.md)
- [MariaDB](./nix/mariadb/README.md)
- [Goose](./nix/goose/README.md)
- [RabbitMQ](./nix/rabbitmq/README.md)
- [NATS and JetStream](./nix/nats/README.md)
- [Temporal](./nix/temporal/README.md)
- [YugabyteDB](./nix/yugabytedb/README.md)
- [Kafka](./nix/kafka/README.md)
- [KMinion](./nix/kminion/README.md)
- [step-ca](./nix/step-ca/README.md)
- [Valkey](./nix/valkey/README.md)
- [Memcached](./nix/memcached/README.md)
- [Weaviate](./nix/weaviate/README.md)
- [Monitoring](./docs/monitoring.md)
  - [Telemetry](./nix/telemetry/README.md)
  - [Alloy collector](./nix/alloy/README.md)
  - [Loki](./nix/loki/README.md)
  - [Mimir](./nix/mimir/README.md)
  - [Tempo](./nix/tempo/README.md)
  - [Pyroscope](./nix/pyroscope/README.md)
  - [GlitchTip](./nix/glitchtip/README.md)
  - [Gatus](./nix/gatus/README.md)
  - [Grafana](./nix/grafana/README.md)
  - [Grafana Image Renderer](./nix/grafana-image-renderer/README.md)
  - [Alertmanager](./nix/alertmanager/README.md)
  - [GoAlert](./nix/goalert/README.md)

## License

Licensed under the [MIT license](LICENSE).
