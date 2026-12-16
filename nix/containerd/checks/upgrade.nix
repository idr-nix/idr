top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.containerd-upgrade = pkgs.testers.runNixOSTest {
      name = "containerd-upgrade";
      imports = with top.self.modules.nixosTest; [nix-store kvm-clock];

      nodes.machine = {
        config,
        extendModules,
        pkgs,
        ...
      }: let
        # Specialisations would keep every version reachable from the
        # booted system. Register independent systems in the VM's store.
        versions = lib.genAttrs ["one" "two" "three"] (tag: let
          package = pkgs.runCommand "test-containerd-${tag}" {} ''
            mkdir -p "$out/bin"
            cp ${pkgs.containerd}/bin/{containerd,containerd-shim-runc-v2} "$out/bin/"
            ln -s ${pkgs.containerd}/bin/ctr "$out/bin/ctr"
          '';
          # Copy the actual executable, not a wrapper still pointing at
          # the same store path in every generation.
          runc = pkgs.runCommand "test-runc-${tag}" {} ''
            install -Dm755 ${pkgs.runc}/bin/.runc-wrapped "$out/bin/runc"
          '';
          runtime = cri: {
            imports = [top.self.modules.service.containerd];
            # The test waits for an automatic release.
            systemd.timers.prune.timerConfig = lib.mkForce {
              OnActiveSec = "1min";
              OnUnitActiveSec = "1min";
            };
            idr.containerd = {
              inherit package runc;
              cri.enable = cri;
              settings.plugins."io.containerd.cri.v1.images".pinned_images.sandbox = lib.mkIf cri "local.test/sleeper:v1";
              settings.plugins."io.containerd.cri.v1.runtime".cni.bin_dirs = lib.mkIf cri ["${plugins.${tag}}/bin"];
              admissionCheck = ["${pkgs.coreutils}/bin/test" "!" "-e" "/run/accepting"];
            };
          };
        in
          (extendModules {
            modules = [
              {
                system.nixos.tags = [tag];
                system.services = {
                  native = runtime false;
                  cri = runtime true;
                };
              }
            ];
          }).config.system.build.toplevel);
        # A new build of the same plugin package in each generation, which
        # leaves the drain identity unchanged.
        plugins = lib.genAttrs ["one" "two" "three"] (tag:
          pkgs.runCommand "cni-plugins-${pkgs.cni-plugins.version}-${tag}" {} ''
            mkdir "$out"
            cp -r ${pkgs.cni-plugins}/bin "$out/bin"
          '');
        initial = config.system.nixos.tags == [];
      in {
        imports = with top.self.modules.nixos; [containerd systemd network secrets sops];
        virtualisation = {
          memorySize = 2048;
          cores = 2;
          # Bound the guest's full GC to the registered test closure,
          # including in an interactive driver outside the build sandbox.
          useNixStoreImage = true;
          additionalPaths = lib.mkIf initial (lib.attrValues versions);
        };
        system.build.runtimeSystems = lib.mkIf initial versions;
        system.build.runtimePlugins = lib.mkIf initial plugins;
        system.switch.enable = true;
        environment.systemPackages = [pkgs.containerd pkgs.cri-tools pkgs.inotify-tools];
        # An address for a Pod's network namespace, with no interface on the host.
        environment.etc."cni/cri/10-test.conflist".text = builtins.toJSON {
          cniVersion = "1.0.0";
          name = "test";
          plugins = [
            {
              type = "dummy";
              ipam = {
                type = "host-local";
                ranges = [[{subnet = "10.88.0.0/24";}]];
              };
            }
          ];
        };
        environment.etc."busybox".source = "${pkgs.busybox}/bin/busybox";
        environment.etc."sleeper.tar.gz".source = pkgs.dockerTools.buildImage {
          name = "local.test/sleeper";
          tag = "v1";
          config.Entrypoint = ["${pkgs.busybox}/bin/busybox" "sleep" "86400"];
        };
      };

      testScript = {nodes, ...}:
        ''
          systems = ${builtins.toJSON (lib.mapAttrs (_: v: toString v) nodes.machine.system.build.runtimeSystems)}
          plugins = ${builtins.toJSON (lib.mapAttrs (_: v: toString v) nodes.machine.system.build.runtimePlugins)}
        ''
        + builtins.readFile ./upgrade.py;
    };
  };
}
