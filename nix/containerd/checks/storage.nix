top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    runtime = top.self.modules.service.containerd;
    name = "a-long-name-for-a-container-runtime-that-needs-a-shorter-shim-path";
    # Supply the preset's persistence settings. A tmpfs root simulates its
    # reset without requiring a particular boot loader or storage stack.
    persistence = {
      options.idr.preset.impermanence = {
        enable = lib.mkOption {default = true;};
        persistDir = lib.mkOption {default = "/keep";};
      };
    };
    modules = with top.self.modules.nixos; [persistence impermanence containerd systemd network secrets sops];
    # Refuse unsafe settings without starting a daemon that would log a secret
    # or use the volatile root. Keep working native settings available.
    secret = {
      path = "/run/key";
      group = "root";
      restartTarget = "key.target";
      reloadTarget = "key.target";
    };
    examples = let
      settings = plugins: {
        imports = [runtime];
        idr.containerd = {
          cri.enable = true;
          settings = {
            inherit plugins;
            debug.level = "debug";
          };
        };
      };
      debug = address: settings {"io.containerd.server.v1.debug" = {inherit address;};};
      images = "io.containerd.cri.v1.images";
      criRuntime = "io.containerd.cri.v1.runtime";
      streaming = enabled: files:
        settings {
          "io.containerd.grpc.v1.cri" = {
            enable_tls_streaming = enabled;
            x509_key_pair_streaming = files;
          };
        };
      pair = {
        tls_cert_file = "/run/cert";
        tls_key_file = secret;
      };
      legacy = {mirrors."example.test".endpoint = ["https://mirror.example.test"];};
      hosts = cri: registries: {
        imports = [runtime];
        idr.containerd = {
          cri.enable = cri;
          inherit registries;
        };
      };
      mirror = header: {"example.test".host."https://mirror.example.test" = {inherit header;};};
      overlay = "io.containerd.snapshotter.v1.overlayfs";
      noPlugin = id: service: lib.recursiveUpdate service {idr.containerd.settings.disabled_plugins = [id];};
      noRPC = noPlugin "io.containerd.grpc.v1.transfer";
      withUnpack = cri: entries:
        lib.recursiveUpdate (settings {
          ${images}.use_local_image_pull = true;
          "io.containerd.transfer.v1.local".unpack_config = entries;
        }) {
          idr.containerd = {
            cri.enable = cri;
            transferSnapshotters = ["nix"];
          };
        };
      unpack = platform: {
        inherit platform;
        snapshotter = "nix";
      };
      client = cri: platform: withUnpack cri [(unpack platform)];
      optional = fallback: let
        entry = unpack "linux";
        skipped =
          entry
          // {
            differ = "erofs";
            optional = true;
          };
      in
        noPlugin "io.containerd.differ.v1.erofs" (withUnpack false ([skipped] ++ lib.optional fallback entry));
      tcpServer = "io.containerd.server.v1.grpc-tcp";
      tcpListener = tls:
        settings {
          "io.containerd.grpc.v1.cri".disable_tcp_service = false;
          ${tcpServer} = {address = "127.0.0.1:16443";} // tls;
        };
      baseSpec = level:
        lib.recursiveUpdate (settings {
          ${criRuntime}.containerd.runtimes.runc.base_runtime_spec = secret;
        }) {
          idr.containerd.settings.debug = {
            inherit level;
            format = "json";
          };
        };
      split = settings {
        ${criRuntime}.containerd.runtimes.runc.snapshotter = "native";
        ${images}.runtime_platforms.runc.platform = "linux";
        "io.containerd.transfer.v1.local".unpack_config = [
          {
            platform = "linux";
            snapshotter = "overlayfs";
          }
        ];
      };
      pulls = local:
        settings {
          ${images} = {
            snapshotter = "native";
            use_local_image_pull = local;
          };
          "io.containerd.transfer.v1.local".unpack_config = [
            {
              platform = "linux";
              snapshotter = "overlayfs";
            }
          ];
        };
    in (top.inputs.nixpkgs.lib.nixosSystem {
      inherit (pkgs.pkgsLinux.stdenv.hostPlatform) system;
      modules =
        modules
        ++ [
          {
            system.stateVersion = "26.11";
            systemd.mounts =
              map (where: {
                inherit where;
                type = "tmpfs";
                what = "tmpfs";
              }) [
                "/var/lib/nested/${overlay}"
                "/var/lib/layers/custom/snapshots"
                "/var/lib/inactive/${overlay}"
                "/var/lib/relocated/${overlay}"
              ];
            system.services = {
              nested = settings {};
              uncollected = measured true;
              layers = settings {${overlay}.root_path = "/var/lib/layers/custom";};
              inactive = noPlugin overlay {imports = [runtime];};
              relocated = settings {${overlay}.root_path = "/var/lib/relocated/custom";};
              literal = settings {${criRuntime}.containerd.runtimes.runc.options.Token = secret;};
              specDebug = baseSpec "debug";
              specTrace = baseSpec "Trace";
              specInfo = baseSpec "info";
              missingCert = tcpListener {tls_ca = secret;};
              missingKey = tcpListener {tls_cert = secret;};
              keyOnly = tcpListener {tls_key = secret;};
              complete = tcpListener {
                tls_ca = secret;
                tls_key = secret;
                tls_cert = secret;
              };
              dormant = settings {${tcpServer}.tls_ca = secret;};
              cniKey = settings {${criRuntime}.cni.conf_template = secret;};
              cniFile = settings {${criRuntime}.cni.conf_template = "/etc/test.template";};
              moved = settings {${criRuntime}.containerd.runtimes.runc.options.shimCgroup = "/other";};
              inherit split;
              disabledHandler = lib.recursiveUpdate split {
                idr.containerd.settings.disabled_plugins = ["io.containerd.snapshotter.v1.native"];
              };
              proxy =
                lib.recursiveUpdate (settings {
                  ${images}.snapshotter = "nix";
                  "io.containerd.transfer.v1.local".unpack_config = [
                    {
                      platform = "linux";
                      snapshotter = "nix";
                    }
                  ];
                }) {
                  idr.containerd.settings.proxy_plugins.nix = {
                    type = "snapshot";
                    address = "/run/nix-snapshotter.sock";
                  };
                };
              token = settings {${images}.registry.headers.X-Token = [secret];};
              mirrors = settings {${images}.registry = legacy;};
              conflict = settings {${images}.registry = legacy // {config_path = "/etc/registry";};};
              closedMirrors = lib.recursiveUpdate (settings {${images}.registry = legacy;}) {
                idr.containerd.allowUndeclaredRegistries = false;
              };
              hostsClient = hosts true {
                "example.test".client = [["/run/cert" secret]];
                "localhost:5000".header.X-Region = "east";
              };
              hostsToken = hosts true (mirror {authorization = "Bearer token";});
              hostsSecret = hosts true (mirror {X-Token = secret;});
              hostsNative = hosts false {"example.test" = {};};
              hostsName = hosts true {"../example.test" = {};};
              hostsPath = lib.recursiveUpdate (hosts true {"example.test" = {};}) {
                idr.containerd.settings.plugins.${images}.registry.config_path = "/etc/registry";
              };
              selfSigned = streaming true {};
              tls = streaming true pair;
              noTLS = streaming false pair;
              noKey = streaming true {inherit (pair) tls_cert_file;};
              noCert = streaming true {inherit (pair) tls_key_file;};
              localClient = client true "linux";
              nativeClient = client false "linux";
              noTransfer = noRPC (client false "linux");
              direct = noRPC (settings {});
              noDiffer = noPlugin "io.containerd.differ.v1.walking" (settings {});
              skipped = optional false;
              fallback = optional true;
              badLocal = client true "windows/amd64";
              badNative = client false "windows/amd64";
              hidden = lib.recursiveUpdate split {idr.containerd.transferSnapshotters = ["native"];};
              public = settings {${images}.registry.headers.X-Region = ["east"];};
              volatile = settings {"io.containerd.snapshotter.v1.overlayfs".root_path = "/var/lib/extra";};
              alias = debug "/run/alias//containerd.sock";
              long = debug ("/run/" + lib.concatStrings (lib.replicate 100 "a"));
              tcp = debug "127.0.0.1:9000";
              local = pulls true;
              mismatch = pulls false;
            };
          }
        ];
    });
    accepts = key: lib.all (a: a.assertion) examples.config.system.services.${key}.assertions;
    separate = source: let
      instance = name: path: {
        imports = [runtime];
        idr.sharedMounts.${name} = {
          source = path;
          target = "/run/views";
        };
        idr.containerd.settings.plugins."io.containerd.snapshotter.v1.overlayfs".root_path = "/run/views/layers";
      };
      machine = examples.extendModules {
        modules = [
          {
            system.services = {
              east = instance "one" "/keep/east";
              west = instance "two" source;
            };
          }
        ];
      };
    in
      !lib.any (a: !a.assertion && lib.hasPrefix "containerd snapshotters" a.message) machine.config.assertions;
    collector = lib.modules.importApply ../../telemetry/checks/collector.nix {inherit top;};
    promql = import ../../telemetry/checks/promql.nix {inherit lib;};
    sourcesOf = machine: machine.system.services.telemetry-collector.idr.telemetry.collector.inventory.sources;
    measured = cri: {
      imports = [runtime];
      idr.containerd = {
        cri.enable = cri;
        metricsPort = 16627;
      };
    };
    # The alert groups as the rulers get them, with their enabled rules.
    alertGroups = lib.mapAttrs (_: source: source.alerts) (sourcesOf
      (top.inputs.nixpkgs.lib.nixosSystem {
        inherit (pkgs.pkgsLinux.stdenv.hostPlatform) system;
        modules =
          modules
          ++ [
            collector
            {
              system.services = {
                standard = measured true;
                adjusted = {
                  imports = [(measured true)];
                  idr.telemetry.alerts.idr-containerd.rules = {
                    IdrContainerdPodNetworkSetupFailing.for = "30m";
                    IdrContainerdSandboxCreationSlow.enable = false;
                  };
                };
                native = measured false;
                unmeasured = {
                  imports = [runtime];
                  idr.containerd.cri.enable = true;
                };
              };
            }
          ];
      }).config);
    alertRules = source: lib.listToAttrs (map (rule: lib.nameValuePair rule.alert rule) alertGroups.${source}.idr-containerd.group.rules);
  in {
    checks.containerd-storage = assert lib.all (key: !accepts key) ["literal" "token" "volatile" "alias" "long" "mismatch" "specDebug" "specTrace" "missingCert" "missingKey" "keyOnly" "cniKey" "moved" "disabledHandler"];
    assert lib.all (key: !accepts key) ["conflict" "noTLS" "noKey" "noCert" "badLocal" "badNative" "hidden"];
    assert lib.all (key: !accepts key) ["nested" "layers" "noTransfer" "noDiffer" "skipped"];
    assert lib.all (key: !accepts key) ["hostsToken" "hostsSecret" "hostsNative" "hostsName" "hostsPath" "closedMirrors"];
    assert accepts "hostsClient";
    assert lib.all accepts ["inactive" "relocated" "direct" "fallback"];
    assert lib.all accepts ["mirrors" "tls" "selfSigned" "localClient" "nativeClient"];
    assert lib.all accepts ["public" "tcp" "local" "complete" "dormant" "cniFile" "specInfo" "split" "proxy"];
    assert separate "/keep/west" && !(separate "/keep/east");
    # Alerts only for CRI runtimes whose metrics a collector scrapes.
    assert examples.config.system.services.uncollected.idr.telemetry.alerts == {};
    assert alertGroups.native == {} && alertGroups.unmeasured == {};
    assert lib.attrNames (alertRules "standard") == ["IdrContainerdContainerStartSlow" "IdrContainerdImagePullsFailing" "IdrContainerdPodNetworkSetupFailing" "IdrContainerdSandboxCreationSlow"];
    # An operator's definitions replace the defaults.
    assert lib.attrNames (alertRules "adjusted") == lib.remove "IdrContainerdSandboxCreationSlow" (lib.attrNames (alertRules "standard"));
    assert (alertRules "adjusted").IdrContainerdPodNetworkSetupFailing.for == "1800s";
      pkgs.testers.runNixOSTest {
        name = "containerd-storage";
        imports = [top.self.modules.nixosTest.kvm-clock];
        nodes.machine = {pkgs, ...}: {
          imports = modules ++ [collector];
          virtualisation = {
            diskImage = null;
            emptyDiskImages = [
              {
                size = 512;
                driveConfig.deviceExtraOpts.serial = "storage";
              }
            ];
            fileSystems."/keep" = {
              device = "/dev/disk/by-id/virtio-storage";
              fsType = "ext4";
              autoFormat = true;
              neededForBoot = true;
            };
          };
          environment.persistence."/keep".directories = [
            "/var/lib/nixos"
            {
              directory = "/var/lib/jobs-images";
              mode = "0700";
            }
          ];
          services.dockerRegistry.enable = true;
          environment.systemPackages = [pkgs.containerd pkgs.cri-tools];
          environment.etc."containerd/mapped/certs.d/127.0.0.1:5000/hosts.toml".text = ''
            server = "http://127.0.0.1:5000"
          '';
          environment.etc."image.tar.gz".source = pkgs.dockerTools.buildImage {
            name = "local.test/probe";
            tag = "v1";
            config.Entrypoint = ["${pkgs.busybox}/bin/busybox" "echo" "offline"];
          };
          system.services = {
            ${name} = {
              imports = [runtime];
              idr.containerd.settings.plugins."io.containerd.snapshotter.v1.overlayfs".root_path = "/var/lib/jobs-images";
            };
            mapped = {
              imports = [(measured true) ../alert-tests.nix];
              # Off by default, and on here for its tests.
              idr.telemetry.alerts.idr-containerd.rules.IdrContainerdEventsDropped.enable = true;
              idr.containerd.settings = {
                disabled_plugins = ["io.containerd.snapshotter.v1.overlayfs"];
                plugins."io.containerd.cri.v1.images".snapshotter = "native";
              };
              idr.dataDirs.default = {
                path = "/keep/mapped";
                requiredMount = "/keep";
              };
            };
          };
        };
        testScript = {nodes, ...}: let
          paths = unit: nodes.machine.system.services.${unit}.idr.containerd.paths;
          monitored = (sourcesOf nodes.machine).mapped;
          endpoint = monitored.metrics.containerd;
        in
          assert promql.tested "mapped" nodes.machine.system.services.mapped monitored.alerts; ''
            jobs = "ctr -a ${(paths name).socket} -n jobs"
            mapped = "ctr -a ${(paths "mapped").socket} -n k8s.io"
            image = "127.0.0.1:5000/probe:v1"
            machine.start()
            machine.succeed("gzip -dc /etc/image.tar.gz >/run/image.tar")
            machine.wait_for_unit("${name}.service")
            machine.succeed(f"{jobs} images import --local /run/image.tar")
            machine.wait_for_open_port(5000)
            machine.succeed(f"{jobs} images push --local --plain-http {image} local.test/probe:v1")
            machine.wait_for_unit("mapped.service")
            pull = "crictl --config=/dev/null --image-endpoint=unix://${(paths "mapped").socket} pull"
            machine.succeed(f"{pull} {image}")
            machine.fail(f"{pull} 127.0.0.1:5000/probe:absent")
            with subtest("the collector scrapes the CRI metrics that the alerts use"):
                scrape = machine.wait_until_succeeds("ip netns exec telemetry-collector curl --noproxy '*' -fsS --max-time 5 http://${endpoint.address}${endpoint.path}", timeout=60).splitlines()
                pulls = [line for line in scrape if line.startswith("containerd_cri_sandboxed_image_pulls_total{")]
                assert sorted(pulls) == [f'containerd_cri_sandboxed_image_pulls_total{{status="{status}"}} 1' for status in ("failure", "success")], pulls
                assert any(line.startswith("containerd_cri_container_events_dropped_total ") for line in scrape), "no counter of dropped events"
            machine.succeed("test -s /keep/var/lib/jobs-images/metadata.db")
            machine.succeed("test -d /keep/var/lib/${name}/io.containerd.content.v1.content")
            machine.succeed("test -d /keep/mapped/data/io.containerd.content.v1.content")
            machine.fail("test -e /keep/var/lib/mapped")
            machine.succeed("touch /var/lib/transient ${(paths name).state}/transient")
            machine.shutdown()
            machine.start()
            machine.wait_for_unit("${name}.service")
            machine.wait_for_unit("mapped.service")
            assert machine.succeed(f"{jobs} run --rm local.test/probe:v1 verify").strip() == "offline"
            assert machine.succeed(f"{mapped} run --rm --snapshotter native {image} verify").strip() == "offline"
            machine.fail("test -e /var/lib/transient")
            machine.fail("test -e ${(paths name).state}/transient")
          '';
      };
  };
}
