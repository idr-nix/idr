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
  idr-netlink = final.callPackage ./idr-netlink {inherit nftables;};
  idr-sip-common = final.callPackage ../sip/common {};
  idr-envoy-sds-api = final.callPackage ../envoy/sds-api {inherit protobuf;};
})
