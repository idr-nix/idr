# etcd whose gRPC proxy keeps each client's own authentication and survives
# the loss of a member.
{etcd}:
etcd.overrideAttrs (old: {
  patches =
    (old.patches or [])
    ++ [
      ../grpc-proxy-disable-kv-cache.patch
      ../grpc-proxy-forward-lease-keepalive.patch
      ../grpc-proxy-reconnect-backoff.patch
      ../grpc-proxy-watch-auth.patch
      ../grpc-proxy-watch-ended.patch
    ];
})
