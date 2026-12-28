top: {lib, ...}: {
  perSystem = {
    config,
    pkgs,
    system,
    ...
  }:
    lib.optionalAttrs (builtins.elem system ["x86_64-linux" "aarch64-linux"]) {
      # One GHC and HLS for every Haskell package in nix/cabal.project. cabal
      # builds the local packages from source; their dependencies come from
      # the package set.
      devshells.default = let
        haskellPackages = pkgs.callPackage ./package-set.nix {};
        local = [haskellPackages.idr-agda-setup haskellPackages.idr-common haskellPackages.idr-netlink haskellPackages.idr-datagram haskellPackages.idr-rendezvous haskellPackages.idr-turn config.packages.idr-connectivity config.packages.idr-connectivity-lan config.packages.idr-etcd-admission config.packages.idr-portmap config.packages.idr-underlay config.packages.idr-shared-mounts config.packages.idr-mesh config.packages.idr-network config.packages.idr-mesh-ca config.packages.idr-mesh-declaration config.packages.idr-mesh-readiness config.packages.idr-ipsec-controller config.packages.idr-envoy-supervisor config.packages.idr-agentgateway-supervisor config.packages.idr-sip-common config.packages.idr-sip-supervisor config.packages.idr-sip-rtpengine config.packages.idr-sip-records config.packages.idr-sip-valkey-loaded config.packages.idr-ceph config.packages.idr-coturn config.packages.idr-oidc-login config.packages.idr-telemetry-follow config.packages.idr-time-sources config.packages.idr-valkey config.packages.idr-rustfs config.packages.idr-forgejo config.packages.idr-weaviate-provision config.packages.idr-nats-provision config.packages.idr-sonarqube-provision config.packages.idr-pdns-provision config.packages.idr-ntfy-relay config.packages.idr-goalert-provision config.packages.idr-listmonk-provision config.packages.idr-vaultwarden];
        names = map (package: package.pname) local;
        dependencies = kind: lib.concatMap (package: package.getCabalDeps.${kind} or []) local;
        external =
          lib.filter (package: package != null && !(builtins.elem (package.pname or "") names))
          (dependencies "setupHaskellDepends" ++ dependencies "libraryHaskellDepends" ++ dependencies "executableHaskellDepends");
      in {
        packages = [
          (haskellPackages.ghcWithPackages (_: lib.unique external))
          pkgs.haskellPackages.haskell-language-server
          # HLS loads the packages with cabal, whose custom setups run agda.
          pkgs.cabal-install
          pkgs.pkg-config
          (lib.getBin pkgs.haskellPackages.Agda)
        ];
        env = [
          {
            name = "PKG_CONFIG_PATH";
            prefix = lib.makeSearchPathOutput "dev" "lib/pkgconfig" (lib.unique (dependencies "libraryPkgconfigDepends" ++ dependencies "executablePkgconfigDepends"));
          }
          {
            name = "LIBRARY_PATH";
            prefix = lib.makeLibraryPath (lib.unique (dependencies "librarySystemDepends" ++ dependencies "executableSystemDepends"));
          }
        ];
      };
    };
}
