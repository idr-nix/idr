top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    system = pkgs.pkgsLinux.stdenv.hostPlatform.system;
    bundle = settings: "${pkgs.writeTextDir "budget/worker.conf" (builtins.toJSON ({
        apiVersion = "kubelet.config.k8s.io/v1beta1";
        kind = "KubeletConfiguration";
      }
      // settings))}/budget";
    rolling = settings: {
      flags.config-dir = "/run/selected/budget";
      requiredReservations = ["cpu" "memory"];
      settings.systemReserved.cpu = "1";
      budgetSource = bundle settings;
    };
    host = top.inputs.nixpkgs.lib.nixosSystem {
      inherit system;
      specialArgs = {inherit (top) inputs;};
      modules = [
        {
          system.services.isolated = {
            imports = with top.self.modules.service; [kubelet local-pods];
            idr.kubelet = {
              flags.kubeconfig = "/run/unwanted";
              settings.enableServer = true;
              settings.staticPodURL = "https://api.invalid";
            };
          };
        }
        ({config, ...}: let
          provider = config.idr.secrets.provider;
          options.full-pcpus-only = "true";
          numa = memory: limits: {
            memoryManagerPolicy = "Static";
            systemReserved = {inherit memory;};
            reservedMemory = [
              {
                numaNode = 0;
                inherit limits;
              }
            ];
          };
          fractional = numa "1436Mi" {memory = "1.5Gi";};
          cpu = extra: {
            settings = {
              cpuManagerPolicy = "static";
              systemReserved.cpu = "1";
              cpuManagerPolicyOptions = extra;
            };
          };
          service = name: overrides: {
            imports = [top.self.modules.service.kubelet];
            idr.kubelet =
              lib.recursiveUpdate {
                nodeName = name;
                nodeIPs = ["10.0.0.2"];
                credentials = {
                  api = {
                    server = "https://api.test";
                    caFile = "/run/ca";
                    client.cert.path = "/run/${name}.crt";
                    client.certKey.path = "/run/${name}.key";
                  };
                  clientCAFile = "/run/callers-ca";
                  issuers = {
                    client = "/run/node-ca";
                    serving = "/run/serving-ca";
                  };
                };
                settings.containerRuntimeEndpoint = "unix:///run/${name}.sock";
              }
              overrides;
          };
        in {
          imports = with top.self.modules.nixos; [sops secrets systemd network kubelet containerd containerd-images];
          system.stateVersion = "26.11";
          idr.secrets.provider.path = "/run/provider.json";
          system.services = lib.mapAttrs service {
            proposed = lib.recursiveUpdate (rolling {maxPods = 23;}) {settings.systemReserved.memory = "1Gi";};
            direct = {
              flags.config-dir = bundle {systemReserved.cpu = null;};
              requiredReservations = ["cpu"];
              settings.systemReserved.cpu = "1";
            };
            badmemory = lib.recursiveUpdate (rolling {systemReserved.memory = "2Gi";}) {
              settings = numa "1Gi" {memory = "1124Mi";};
            };
            mixedpages.settings = numa "1Gi" {
              memory = "1124Mi";
              hugepages-2Mi = "2Mi";
            };
            fractional.settings = fractional;
            normalized = {
              settings = fractional;
              flags.config-dir = bundle {maxPods = 23;};
            };
            alpha = cpu {align-by-socket = "true";};
            enabled = lib.recursiveUpdate (cpu {align-by-socket = "true";}) {
              settings.featureGates = {
                CPUManagerPolicyAlphaOptions = true;
                NativeHistograms = false;
              };
            };
            unknown = cpu {invalid = "true";};
            notbool = cpu {full-pcpus-only = "yes";};
            missingbudget = rolling {maxPods = 23;};
            removed = rolling {
              systemReserved.cpu = null;
              kubeReserved.memory = "1Gi";
            };
            invalidbudget = rolling {
              maxPods = -1;
              kubeReserved.memory = "1Gi";
            };
            runtimeonly = {
              flags.config-dir = "/run/generated";
              requiredReservations = ["memory"];
            };
            limited = {
              requiredReservations = ["cpu"];
              settings.reservedSystemCPUs = "0";
            };
            mixed.identityFile = "/run/mixed/identity.json";
            untrusting.credentials.issuers = null;
            partial.nodeIPs = null;
            dynamic = {
              nodeName = null;
              nodeIPs = null;
              identityFile = "/run/dynamic/identity.json";
              credentials = {
                api.client = null;
                api.tokenFile = provider;
                serving.cert.path = "/run/server.crt";
                serving.certKey.path = "/run/server.key";
              };
            };
            missing.settings = {
              memoryManagerPolicy = "Static";
              systemReserved.memory = "1Gi";
            };
            huge.settings = {
              memoryManagerPolicy = "Static";
              reservedMemory = [
                {
                  numaNode = 0;
                  limits."hugepages-2Mi" = "2Mi";
                }
              ];
            };
            negative.settings = {
              memoryManagerPolicy = "Static";
              reservedMemory = [
                {
                  numaNode = 0;
                  limits.memory = "-100Mi";
                }
                {
                  numaNode = 1;
                  limits.memory = "200Mi";
                }
              ];
            };
            implicit.settings.cpuManagerPolicyOptions = options;
            reverted.settings = {
              cpuManagerPolicy = "none";
              cpuManagerPolicyOptions = options;
            };
            configonly.flags.image-credential-provider-config = provider;
            binariesonly.flags.image-credential-provider-bin-dir = "/run/plugins";
            missinglock.flags.exit-on-lock-contention = true;
            emptylock.flags = {
              exit-on-lock-contention = "1";
              lock-file = "";
            };
            defaults = {
              settings.cpuManagerPolicyOptions.full-pcpus-only = null;
              flags.exit-on-lock-contention = false;
            };
            valid = {
              settings = {
                topologyManagerScope = "pod";
                cpuManagerPolicy = "static";
                cpuManagerPolicyOptions = options;
                memoryManagerPolicy = "Static";
                systemReserved = {
                  cpu = "1";
                  memory = "1Gi";
                };
                reservedMemory = [
                  {
                    numaNode = 0;
                    limits.memory = "1124Mi";
                  }
                ];
              };
              flags = {
                image-credential-provider-config = provider;
                image-credential-provider-bin-dir = "/run/plugins";
                exit-on-lock-contention = true;
                lock-file = "/run/valid.lock";
              };
            };
          };
        })
      ];
    };
    machine = host.config;
    changed =
      (host.extendModules {
        modules = [
          {
            system.services.proposed.idr.kubelet.budgetSource = lib.mkForce (bundle {maxPods = 24;});
            system.services.valid.idr.kubelet.settings.featureGates.PodLevelResourceManagers = true;
            system.services.defaults.idr.kubelet.settings.featureGates.PodLevelResourceManagers = true;
          }
        ];
      }).config;
    # Both complete budgets work. Only a coupled turn can move the
    # reservations into the selection before the new base starts.
    incoming = host.extendModules {
      modules = [
        {
          system.services.proposed.idr.kubelet.settings.systemReserved = lib.mkForce {};
        }
      ];
    };
    moved =
      (incoming.extendModules {
        modules = [
          {
            system.services.proposed.idr.kubelet.budgetSource = lib.mkForce (bundle {
              systemReserved = {
                cpu = "1";
                memory = "1Gi";
              };
            });
          }
        ];
      }).config;
    guard = config: name: config.system.services.${name}.idr.kubelet.drainTriggers;
    budget = config: name:
      lib.findSingle (d: (d.name or "") == "check-kubelet-budget-${name}")
      (throw "Missing budget check") (throw "Duplicate budget check")
      config.system.checks;
    refused = name: pkgs.testers.testBuildFailure (budget machine name);
    failed = name: map (a: a.message) (lib.filter (a: !a.assertion) machine.system.services.${name}.assertions);
    rejects = name: option: lib.any (lib.hasInfix option) (failed name);
    validation = name:
      lib.findSingle (d: (d.name or "") == "check-kubelet-configuration")
      (throw "Missing kubelet validation") (throw "Duplicate kubelet validation")
      machine.systemd.services.${name}.restartTriggers;
  in {
    checks.kubelet-evaluation = assert rejects "mixed" "identityFile";
    assert rejects "untrusting" "credentials.issuers";
    assert rejects "isolated" "additional flags";
    assert rejects "isolated" "enableServer";
    assert rejects "isolated" "staticPodURL";
    assert !(machine.system.services.isolated.idr.kubelet.paths ? kubeconfig);
    assert rejects "partial" "nodeIPs";
    assert failed "dynamic" == [];
    assert rejects "missing" "reservedMemory";
    assert rejects "huge" "reservedMemory";
    assert rejects "negative" "reservedMemory";
    assert rejects "implicit" "cpuManagerPolicyOptions";
    assert rejects "reverted" "cpuManagerPolicyOptions";
    assert rejects "configonly" "image-credential-provider-bin-dir";
    assert rejects "binariesonly" "image-credential-provider-config";
    assert rejects "missinglock" "lock-file";
    assert rejects "emptylock" "lock-file";
    assert failed "defaults" == [] && failed "valid" == [];
    assert failed "proposed" == [] && failed "runtimeonly" == [] && failed "limited" == [];
    assert machine.systemd.units."proposed.service".unit == changed.systemd.units."proposed.service".unit;
    assert machine.systemd.services.proposed.restartTriggers == changed.systemd.services.proposed.restartTriggers;
    assert budget machine "proposed" != budget changed "proposed";
    assert guard machine "proposed" == guard changed "proposed";
    assert guard machine "proposed" != guard moved "proposed";
    assert guard incoming.config "proposed" == guard moved "proposed";
    assert guard machine "valid" != guard changed "valid";
    assert guard machine "defaults" == guard changed "defaults";
      pkgs.runCommand "kubelet-evaluation" {} ''
        ${lib.concatMapStringsSep "\n" (name: "test -s ${validation name}") ["defaults" "valid" "dynamic" "proposed" "runtimeonly" "limited" "enabled"]}
        test -e ${budget machine "proposed"}
        test -e ${budget changed "proposed"}
        test -e ${budget moved "proposed"}
        grep -q 'positive cpu reservation' ${pkgs.testers.testBuildFailure (budget incoming.config "proposed")}/testBuildFailure.log
        grep -q 'positive cpu reservation' ${refused "direct"}/testBuildFailure.log
        grep -q 'reservedMemory totals' ${refused "badmemory"}/testBuildFailure.log
        grep -q 'cannot reserve hugepages-2Mi' ${pkgs.testers.testBuildFailure (validation "mixedpages")}/testBuildFailure.log
        grep -q 'cannot convert memory to int64' ${pkgs.testers.testBuildFailure (validation "fractional")}/testBuildFailure.log
        test -s ${validation "normalized"}
        test -e ${budget machine "normalized"}
        grep -q 'Alpha-level Options not enabled' ${pkgs.testers.testBuildFailure (validation "alpha")}/testBuildFailure.log
        grep -q 'unknown CPU Manager Policy option' ${pkgs.testers.testBuildFailure (validation "unknown")}/testBuildFailure.log
        grep -q 'bad value for option' ${pkgs.testers.testBuildFailure (validation "notbool")}/testBuildFailure.log
        grep -q 'positive memory reservation' ${refused "missingbudget"}/testBuildFailure.log
        grep -q 'positive cpu reservation' ${refused "removed"}/testBuildFailure.log
        grep -q 'maxPods' ${refused "invalidbudget"}/testBuildFailure.log
        touch "$out"
      '';
  };
}
