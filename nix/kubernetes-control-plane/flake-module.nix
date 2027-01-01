top: {lib, ...}: let
  clients = ["kube-controller-manager" "kube-scheduler"];
  components = ["kube-apiserver"] ++ clients;
  versions = import ./version.nix lib;
in {
  imports = top.idr-lib.importModules ./checks top;

  perSystem = {pkgs, ...}: {
    idr.packages.idr-kubernetes-control-plane = {
      package = pkgs.callPackage ./program {};
      update = pkgs.writers.writeNu "update-idr-kubernetes-control-plane" ''
        cd nix/kubernetes-control-plane/program
        let spec = (^${lib.getExe' pkgs.cabal2nix "cabal2nix"} .)
        $spec | ^${lib.getExe pkgs.alejandra} --quiet | save --force package.nix
      '';
    };
  };
  flake.modules = {
    service = lib.genAttrs components (name: import ./service.nix top name);
    nixos.kubernetes-control-plane = {
      config,
      options,
      pkgs,
      ...
    }: let
      servers = top.idr-lib.concatMapServices (unit: service:
        lib.optional (service.idr ? kube-apiserver) {
          inherit unit;
          inherit (service.idr.kube-apiserver) port nodeAuthorities;
          version = versions.effective service.idr.kube-apiserver;
          oldest = versions.oldest service.idr.kube-apiserver;
          running = "/run/credentials/${unit}.service/idr-kubernetes-version";
          mesh =
            if service.idr.mesh.enable or false
            then {inherit (service.idr.mesh) id cluster;}
            else null;
        })
      config.system.services;
      # Only a direct loopback connection to a named API namespace
      # identifies a local client without resolving its URL at runtime.
      localClients = top.idr-lib.concatMapServices (unit: service: let
        api = lib.findFirst (server: server.unit == (service.idr.network.join or null)) null servers;
        check = name: let
          client = service.idr.${name};
          version = versions.effective client;
          local = host: client.api.server == "https://${host}:${toString api.port}";
        in
          lib.optional (service.idr ? ${name} && api != null && lib.any local ["[::1]" "127.0.0.1"]) {
            assertion =
              versions.adjacent api.version version
              && version.minor <= api.version.minor
              || (version.major == api.version.major && (versions.oldest client).minor <= api.version.minor && version.minor >= api.version.minor);
            message = "${unit} must match the minor version of its local API server ${api.unit} or be one version older.";
          };
      in
        lib.concatMap check clients)
      config.system.services;
      guard = "${lib.getExe top.self.packages.${pkgs.stdenv.hostPlatform.system}.idr-kubernetes-control-plane} version";
      # fsnotify follows the old inode across a SOPS symlink switch until
      # the old generation is removed.
      k = top.idr-lib.kubernetes;
      retained = unit: service: let
        leaves =
          lib.concatMap (name: k.leafSecrets (service.idr.${name}.serving or null)) components
          ++ lib.filter top.idr-lib.isSecret (map (flag: lib.last (lib.toList (service.idr.kube-apiserver.flags.${flag} or null))) ["proxy-client-cert-file" "proxy-client-key-file"]);
        signing = k.controller (service.idr.kube-controller-manager.signers or null);
      in
        lib.concatMap (s:
          lib.optional ((s.source.sopsFile or null) != null) {
            service = unit;
            target = s.restartTarget;
          }) (leaves ++ signing.secrets);
    in {
      imports = [(import ./signers.nix top servers)];
      config =
        lib.optionalAttrs (options.idr ? secrets-restarts) {
          idr.secrets-restarts =
            lib.mkIf ((config.sops.keepGenerations or 1) != 1)
            (top.idr-lib.concatMapServices retained config.system.services);
        }
        // {
          assertions =
            localClients
            ++ map (api: {
              assertion = api.mesh == null || lib.all (other: api.mesh != other.mesh || versions.adjacent api.version other.version) servers;
              message = "Kubernetes API servers of the same mesh service as ${api.unit} must be within one minor version of each other.";
            })
            servers;
          # Check before NixOS stops a serving API or installs a boot default.
          system.preSwitchChecks = lib.listToAttrs (map (api:
            lib.nameValuePair "idr-kubernetes-version-${api.unit}" ''
              if [ -f ${lib.escapeShellArg api.running} ]; then
                ${guard} check ${lib.escapeShellArg (builtins.toJSON [api.oldest api.version])} < ${lib.escapeShellArg api.running}
              fi
            '')
          servers);
        };
    };
  };
}
