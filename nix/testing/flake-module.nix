top: {lib, ...}: let
  importTestModule = path: {
    # Catalog consumers can import both base and its individual modules.
    key = toString path;
    imports = [(lib.modules.importApply path top)];
  };
in {
  # Projects import the IDR framework. Its checks belong only to IDR's own flake.
  imports =
    top.idr-lib.importApplyAll top [
      ../acme-dns/checks/service.nix
      ../clamav/checks/service.nix
      ../connectivity/portmap/check.nix
      ../connectivity/checks/relay.nix
      ../connectivity/lan/checks/discovery.nix
      ../connectivity/datagram/checks/datagram.nix
      ../connectivity/nats/checks/rendezvous.nix
      ../connectivity/turn/check/default.nix
      ../connectivity/server/checks/server.nix
      ../continuwuity/checks/ha.nix
      ../continuwuity/checks/rtc.nix
      ../continuwuity/checks/server.nix
      ../dex/checks/service.nix
      ../element-web/checks/web.nix
      ../forgejo-runner/checks/webhook.nix
      ../envoy/checks/forward-proxy.nix
      ../etcd/admission/checks/admission.nix
      ../etcd/etcd-proxy/checks/etcd-proxy-service.nix
      ../gatus/checks/service.nix
      ../grafana-image-renderer/checks/service.nix
      ../imgproxy/checks/service.nix
      ../goalert/checks/service.nix
      ../jellyfin/checks/service.nix
      ../listmonk/checks/service.nix
      ../livekit/checks/cluster.nix
      ../livekit/checks/rotation.nix
      ../livekit/checks/standalone.nix
      ../livekit-egress/checks/recording.nix
      ../livekit-egress/checks/web.nix
      ../livekit-ingress/checks/streams.nix
      ../livekit-ingress/checks/whip.nix
      ../livekit-sip/checks/bridge.nix
      ../livekit-sip-resources/checks/resources.nix
      ../mariadb/checks/service.nix
      ../mautrix-telegram/checks/bridge.nix
      ../nats/checks/service.nix
      ../ntfy/checks/service.nix
      ../pdns/checks/service.nix
      ../pdns-recursor/checks/service.nix
      ../renovate/checks/service.nix
      ../rspamd/checks/service.nix
      ../sonarqube/checks/oidc.nix
      ../sonarqube/checks/service.nix
      ../temporal/checks/oidc.nix
      ../temporal/checks/service.nix
      ../vaultwarden/checks/service.nix
      ../weaviate/checks/service.nix
    ]
    ++ lib.concatMap (directory: top.idr-lib.importModules directory top) [
      ../cilium/checks
      ../containerd-images/checks
      ../containerd/checks
      ../goose/checks
      ../glitchtip/checks
      ../forgejo/checks
      ../idr/certs/checks
      ../idr/deploy/checks
      ../idr/documentation/checks
      ../idr/files/checks
      ../idr/git-hooks/checks
      ../idr/modules/checks
      ../idr/packages/checks
      ../idr/qemu/checks
      ../idr/roles/checks
      ../idr/search/checks
      ../idr/sops/checks
      ../kubelet/checks
      ../kubernetes-addons/checks
      ../kubernetes-api-network/checks
      ../kubernetes-bootstrap/checks
      ../kubernetes-ceph-csi/checks
      ../kubernetes-control-plane/checks
      ../kubernetes-drain/checks
      ../kubernetes-enrollment/checks
      ../kubernetes-node/checks
      ../kubernetes-pki/checks
      ../kubernetes-pod-mesh/checks
      ../kubernetes-pod-mesh/worker/checks
      ../kubernetes-state/checks
      ../kubevirt/checks
      ../kumomta/checks
      ../nginx/checks
      ../secrets/checks
    ];

  flake.modules.nixosTest = {
    base = importTestModule ./base.nix;
    direnv = importTestModule ./direnv.nix;
    disk-storage = importTestModule ./disk-storage.nix;
    kvm-clock = importTestModule ./kvm-clock.nix;
    nix = importTestModule ./nix.nix;
    nix-store = importTestModule ./nix-store.nix;
    operator = importTestModule ./operator.nix;
    sops-key = importTestModule ./sops-key.nix;
    ssh-git = importTestModule ./ssh-git.nix;
  };
}
