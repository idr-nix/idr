{
  haskell,
  haskellPackages,
  protobuf,
  nftables,
}:
# The GHC package set of idr's Haskell programs, with idr's own libraries.
haskellPackages.extend (final: previous: {
  # The supplied Setup.hs generates the Haskell API from etcd's .proto files.
  proto-lens-etcd = haskell.lib.overrideCabal previous.proto-lens-etcd (old: {
    broken = false;
    libraryToolDepends = (old.libraryToolDepends or []) ++ [protobuf];
  });
  idr-agda-setup = final.callPackage ./idr-agda-setup {};
  idr-common = final.callPackage ./idr-common {};
  idr-kubernetes = final.callPackage ./idr-kubernetes {};
  idr-netlink = final.callPackage ./idr-netlink {inherit nftables;};
  idr-datagram = final.callPackage ../connectivity/datagram {};
  idr-rendezvous = final.callPackage ../connectivity/nats {};
  idr-turn = final.callPackage ../connectivity/turn {};
  idr-underlay = final.callPackage (import ../connectivity/library.nix ../connectivity/physical) {};
  idr-sip-common = final.callPackage ../sip/common {};
  idr-livekit-common = final.callPackage ../livekit/common {};
  idr-envoy-sds-api = final.callPackage ../envoy/sds-api {inherit protobuf;};
  idr-csi-api = final.callPackage ../kubernetes-ceph-csi/node/api {inherit protobuf;};
  idr-worker-api = final.callPackage ../kubernetes-pod-mesh/worker/api {inherit protobuf;};
})
