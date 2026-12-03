# An etcd call cut short leaves its connection unused rather than broken, so
# discovery reconnects instead of ending silently. Runs against a local etcd.
top: {lib, ...}: {
  perSystem = {
    pkgs,
    self',
    system,
    ...
  }:
    lib.optionalAttrs (builtins.elem system ["x86_64-linux" "aarch64-linux"]) {
      checks.mesh-etcd-cut-short = let
        haskellPackages = pkgs.callPackage ../../haskell/package-set.nix {};
        ghc = haskellPackages.ghcWithPackages (_: lib.filter (p: p != null) self'.packages.idr-mesh.getCabalDeps.executableHaskellDepends);
      in
        pkgs.runCommand "mesh-etcd-cut-short" {nativeBuildInputs = [ghc pkgs.etcd];} ''
          ghc -XGHC2021 -threaded -i${../src} -outputdir build -o cut-short ${./cut-short.hs}
          # A resolver stuck joining a worker can mask even a Haskell timeout.
          timeout -k 5 15 ./cut-short --lookup-cancellation
          # Ports and a member of its own, which it checks before changing
          # anything: without a sandbox, other etcds may listen nearby.
          port=$((20000 + RANDOM % 20000))
          member="idr-cut-short-$$-$RANDOM"
          etcd="http://127.0.0.1:$port"
          peer="http://127.0.0.1:$((port + 1))"
          etcd --name "$member" --data-dir data --listen-client-urls "$etcd" --advertise-client-urls "$etcd" \
            --listen-peer-urls "$peer" --initial-advertise-peer-urls "$peer" \
            --initial-cluster "$member=$peer" > etcd.log 2>&1 &
          server=$!
          trap 'kill $server 2> /dev/null' EXIT
          for _ in $(seq 100); do
            kill -0 $server || { cat etcd.log; exit 1; }
            etcdctl --endpoints "$etcd" member list 2> /dev/null | grep -q "$member" && break
            sleep 0.2
          done
          etcdctl --endpoints "$etcd" member list | grep -q "$member"
          etcdctl --endpoints "$etcd" user add root:secret > /dev/null
          etcdctl --endpoints "$etcd" auth enable
          echo secret > password
          ./cut-short "$etcd" root password
          touch $out
        '';
    };
}
