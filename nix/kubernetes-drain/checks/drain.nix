top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    k = top.idr-lib.kubernetes;
    bin = "${pkgs.kubernetes}/bin";
    pki = "/run/fixture";
    secret = file: {
      path = "${pki}/${file}";
      group = "fixture";
      reloadTarget = "fixture.target";
      restartTarget = "fixture.target";
    };
    leaf = name: {
      cert = secret "${name}.crt";
      certKey = secret "${name}.key";
    };
    api = name: {
      server = "https://192.168.1.51:6443";
      tlsServerName = "drain.test";
      caFile = "${pki}/ca.crt";
      client = leaf name;
    };
    node = name: "${name}.222222222222.mesh";
    ip = name:
      if name == "east"
      then "192.168.1.51"
      else if name == "west"
      then "192.168.1.52"
      else "192.168.1.53";
    image = pkgs.dockerTools.buildImage {
      name = "local.test/probe";
      tag = "v1";
      config.Entrypoint = ["${pkgs.busybox}/bin/busybox" "sleep" "86400"];
    };
    bundle = maxPods:
      pkgs.writeTextDir "budget/node.conf" (builtins.toJSON {
        apiVersion = "kubelet.config.k8s.io/v1beta1";
        kind = "KubeletConfiguration";
        inherit maxPods;
      });
    broken = pkgs.runCommand "failing-worker" {} ''
      cp -r ${bundle 42} "$out"
      chmod +w "$out"
      touch "$out/broken"
    '';
    runtime = pkgs.callPackage ../../kubernetes-node/runtime {};
    workerIds = isolation:
      pkgs.writeText "worker-ids.json" (builtins.toJSON {
        pool = [
          {
            first = 524288;
            count = 1048576;
          }
        ];
        excluded = [];
        workers.pool = {
          slots = 2;
          inherit isolation;
        };
        defaultSlots = 2;
        stateDirectory = "/var/lib/worker-ids";
        metricsFile = "/run/worker-ids.prom";
      });
    # Settings of the real worker runtime, as kubernetes-node writes them.
    workerRuntime = identityFile: isolation:
      pkgs.writeText "worker-runtime-${isolation}.json" (builtins.toJSON {
        unit = "pool";
        inherit identityFile isolation;
        transport = "mesh";
        machine = workerIds isolation;
        maxPods = 2;
        slots = 2;
        units = [];
        paths = [];
        devices = "/run/idr-worker-devices/pool";
        kubelet = {};
        cri = {};
        cni = {};
        owned = [
          {
            path = "/srv/worker-kubelet";
            mode = 488;
          }
        ];
        binds = [
          {
            source = "/srv/worker-kubelet";
            target = "/var/lib/kubelet";
            shared = true;
          }
        ];
        kubeletRoot = "/srv/worker-kubelet";
        initProgram = lib.getExe runtime;
      });
    # Stands in for the device plugin and CSI servers of provider Pods.
    listener = pkgs.writers.writeNu "provider-listener" ''
      def main [...sockets: path] {
        for socket in $sockets { ^${pkgs.coreutils}/bin/mkdir -p ($socket | path dirname) }
        let listen = $sockets | each {|socket| [--listen $socket] } | flatten
        exec ${pkgs.systemd}/bin/systemd-socket-activate --accept ...$listen ${pkgs.coreutils}/bin/true
      }
    '';
    host = infra: name: {config, ...}: let
      control = name == "east";
      instance = unit: workerName: let
        worker = config.system.services.${unit};
        drain = worker.idr.kubernetes-drain;
        runtime = worker.services.runtime.idr.containerd;
        kl = worker.services.kubelet.idr.kubelet;
      in {
        imports = [top.self.modules.service.kubernetes-drain];
        systemd.service.enable = false;
        idr.kubernetes-drain = {
          managementUnit = unit;
          identityFile = toString (pkgs.writeText "identity.json" (builtins.toJSON {
            version = 1;
            nodeName = node workerName;
            nodeIPs = [(ip workerName)];
          }));
          kubeletUnit = "${unit}-kubelet";
          cniUnit = "${unit}-cni";
          cniLifetime = "${unit}-cni.service";
          runtimeUnit = "${unit}-runtime";
          runtimeSocket = runtime.paths.socket;
          readyCheck = ["${pkgs.coreutils}/bin/test" "!" "-e" "/run/hold"];
          controller = {
            host = "drain.test";
            port = 9444;
            caFile = "${pki}/ca.crt";
          };
          enrollment = {
            bindingFile = "${pki}/${node workerName}";
            signDrain = [
              (lib.getExe top.self.packages.${pkgs.stdenv.hostPlatform.system}.idr-kubernetes-enrollment)
              "sign"
              (toString (pkgs.writeText "test-signer.json" (builtins.toJSON {
                cluster = "blue";
                state = "/run/${unit}-keys";
              })))
            ];
          };
          rolling.bundle = bundle 42;
          # Stands in for a storage driver that has replaced a key.
          restageChecks = [
            [
              (pkgs.writers.writeNu "outdated-volumes" ''
                let file = "/run/restage-${unit}"
                if ($file | path exists) { print --no-newline (open --raw $file) }
              '')
            ]
          ];
        };
        services = {
          runtime = {
            imports = [top.self.modules.service.containerd];
            idr.sharedMounts = kl.runtimeMounts;
            idr.drain.triggers = kl.drainTriggers;
            idr.containerd = {
              cri.enable = true;
              admissionCheck = drain.closedCheck;
              settings.plugins = {
                "io.containerd.cri.v1.images".pinned_images.sandbox = "local.test/probe:v1";
                "io.containerd.cri.v1.runtime".cni = {
                  bin_dirs = ["${pkgs.cni-plugins}/bin"];
                  conf_dir = "/etc/cni/net.d";
                };
              };
            };
          };
          cni = {
            idr.drain.check = drain.runtimeDrainedCheck;
            process.argv = ["${pkgs.coreutils}/bin/sleep" "infinity"];
          };
          kubelet = {
            imports = [top.self.modules.service.kubelet];
            systemd.service = {
              after = ["${unit}-runtime.service"];
              serviceConfig.ExecStartPre = [
                "${pkgs.coreutils}/bin/test ! -e ${drain.current}/broken"
                # Stands in for a slow start.
                (pkgs.writers.writeNu "slow" ''while ("/run/slow-${unit}-kubelet" | path exists) { sleep 200ms }'')
              ];
              # Stands in for a start condition such as a version gate.
              serviceConfig.ExecCondition = ["${pkgs.coreutils}/bin/test ! -e /run/hold-${unit}-kubelet"];
              unitConfig.ConditionPathExists = "${pki}/${unit}.key";
            };
            idr.kubelet = {
              nodeName = node workerName;
              nodeIPs = [(ip workerName)];
              credentials = {
                mode = "preissued";
                api = api unit;
                clientCAFile = "${pki}/ca.crt";
                serving = leaf "serving";
              };
              flags.config-dir = "${drain.current}/budget";
              settings = {
                containerRuntimeEndpoint = "unix://${runtime.paths.socket}";
                nodeStatusUpdateFrequency = "3s";
              };
            };
          };
        };
      };
      changed = {
        system.services.pool.idr.kubernetes-drain.rolling = {
          bundle = lib.mkForce (bundle 57);
          wait = 0;
        };
        environment.etc.unrelated.text = "new host";
      };
      disruptive.system.services.pool.services.runtime.idr.drain.triggers = ["disruptive"];
    in {
      imports = with top.self.modules.nixos; [
        systemd
        secrets
        sops
        network
        containerd
        kubelet
        kubernetes-drain
        {options.fixture.sibling = lib.mkEnableOption "the sibling worker on west" // {default = true;};}
      ];
      virtualisation = {
        memorySize =
          if control
          then 3900
          else 2048;
        cores = 3;
        diskSize = 4096;
      };
      networking.interfaces.eth1.ipv4.addresses =
        [
          {
            address = ip name;
            prefixLength = 24;
          }
        ]
        ++ lib.optional (!control) {
          address = ip "other";
          prefixLength = 24;
        };
      networking.hosts."192.168.1.51" = ["drain.test"];
      networking.firewall.allowedTCPPorts = lib.optionals control [6443 9444];
      users.groups.fixture = {};
      systemd.targets.fixture = {};
      environment.systemPackages = [pkgs.openssl pkgs.cri-tools pkgs.kubectl pkgs.jq pkgs.containerd];
      environment.etc = {
        "image.tar.gz".source = image;
        "worker-runtime.json" = lib.mkIf (control && infra) {
          text = builtins.toJSON ({
              program = lib.getExe runtime;
              inherit listener;
            }
            // lib.genAttrs ["host" "userNamespace"] (workerRuntime config.system.services.pool.idr.kubernetes-drain.identityFile));
        };
        "guest-shell" = lib.mkIf (control && infra) {text = "${pkgs.busybox}/bin/busybox";};
        "admin" = lib.mkIf control {source = k.kubeconfigFile pkgs (api "admin");};
        "migration.json" = lib.mkIf (control && infra) {
          text = builtins.toJSON {
            apiVersion = "v1";
            kind = "List";
            items = config.system.services.controller.idr.kubernetes-drain-controller.migrationAdmission;
          };
        };
        # Pod replacements, as bootstrap's Pod isolation installs them.
        "replacements.json" = lib.mkIf control {
          text = builtins.toJSON {
            apiVersion = "v1";
            kind = "List";
            items =
              lib.filter (r: r.kind == "CustomResourceDefinition")
              # The definition does not depend on the configuration.
              (import ../../kubernetes-bootstrap/isolation.nix {
                inherit lib;
                cfg = {};
              }).resources;
          };
        };
        "bootstrap.json" = lib.mkIf control {
          text = builtins.toJSON {
            apiVersion = "v1";
            kind = "List";
            items = config.system.services.controller.idr.kubernetes-drain-controller.resources ++ config.system.services.controller.idr.kubernetes-enrollment-reader.resources;
          };
        };
        "cni/net.d/10-loopback.conflist".text = builtins.toJSON {
          name = "fixture";
          cniVersion = "1.0.0";
          plugins = [{type = "loopback";}];
        };
      };
      specialisation = {
        sync.configuration = disruptive;
        group.configuration = lib.mkIf (!control) {
          system.services = lib.genAttrs ["pool" "sibling"] (_: {
            services.runtime.idr.drain.triggers = ["shared"];
          });
        };
        failedHost.configuration = lib.mkIf (!control) {
          imports = [disruptive];
          systemd.services.ordinary.serviceConfig.ExecStart = lib.mkForce "${pkgs.coreutils}/bin/false";
        };
        failedBundle.configuration = lib.mkIf (!control) {
          system.services.pool.idr.kubernetes-drain.rolling.bundle = lib.mkForce broken;
        };
        failedSibling.configuration = lib.mkIf (!control) {
          imports = [disruptive];
          system.services.sibling.idr.kubernetes-drain.rolling.bundle = lib.mkForce broken;
        };
        # Holds the activation after the drain has stopped the worker.
        stalled.configuration = lib.mkIf (!control) {
          imports = [disruptive];
          systemd.services.stall = {
            wantedBy = ["multi-user.target"];
            serviceConfig = {
              Type = "oneshot";
              ExecStart = pkgs.writers.writeNu "stall" ''
                while ("/run/stall" | path exists) { sleep 200ms }
              '';
            };
          };
        };
        removed.configuration = lib.mkIf (!control) {
          imports = [changed];
          # Another cluster can have a Node with the name of pool's worker.
          idr.kubernetes-drain.retire.sibling = [(node "west") (node "other")];
          idr.kubernetes-drain.preDrainChecks = [
            [(lib.getExe runtime) "ids" "check" "/run/proposed-ids" (toString (workerIds "userNamespace"))]
          ];
          fixture.sibling = false;
        };
        blocked.configuration.imports = [disruptive changed];
        async.configuration = changed;
        bounded.configuration = {
          imports = [changed];
          system.services.pool.idr.kubernetes-drain.rolling.wait = lib.mkForce 2;
        };
        fail.configuration = {
          imports = [changed];
          systemd.services.ordinary.serviceConfig.ExecStart = lib.mkForce "${pkgs.coreutils}/bin/false";
        };
      };
      idr.kubernetes-drain.postRecoveryUnits = ["publisher.service"];
      idr.kubernetes-drain.switchTimeouts = [140 220];
      assertions = lib.optional control {
        # One worker, including a possible restage and the end of a shutdown.
        assertion =
          config.idr.deploy.minimumActivationTimeout
          >= 6
          * config.system.services.pool.idr.kubernetes-drain.rolling.timeoutSeconds
          + 220
          + config.systemd.services.rollout.serviceConfig.TimeoutStartSec;
        message = "The deployment must cover the drain, the longest switch job and the deferred rollout in sequence.";
      };
      systemd.services.publisher = {
        unitConfig.ConditionPathExists = "!/run/idr-kubernetes-drain/hold-publishers";
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          ExecStart = [
            "${pkgs.systemd}/bin/systemctl is-active pool-kubelet.service"
            "${pkgs.coreutils}/bin/test ! -e /var/lib/idr-kubernetes-drain/operation"
            "${pkgs.coreutils}/bin/touch /run/published"
            "${pkgs.coreutils}/bin/test ! -e /run/reject-publish"
          ];
        };
      };
      idr.kubernetes-drain.postRecoveryWaits = ["rollout.service"];
      systemd.services.rollout = {
        wantedBy = ["multi-user.target"];
        unitConfig.ConditionPathExists = "!/run/idr-kubernetes-drain/hold-publishers";
        serviceConfig = {
          Type = "oneshot";
          TimeoutStartSec = 330;
          ExecStart = pkgs.writers.writeNu "rollout" ''
            while ("/run/hold-rollout" | path exists) { sleep 200ms }
            if ("/run/reject-rollout" | path exists) { exit 1 }
          '';
        };
      };
      systemd.services.ordinary = {
        wantedBy = ["multi-user.target"];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          ExecStart = "${pkgs.coreutils}/bin/true";
        };
      };
      system.services.pool = {
        imports = [(instance "pool" name)];
        idr.kubernetes-drain.runtimeFile = lib.mkIf (control && infra) "/run/idr-kubernetes-runtime/pool.json";
      };
      system.services.sibling = lib.mkIf (!control && config.fixture.sibling) (instance "sibling" "other");

      system.services.controller = lib.mkIf control {
        imports = with top.self.modules.service; [kubernetes-drain-controller kubernetes-enrollment-reader];
        idr.kubernetes-enrollment-reader = {
          api = api "controller";
          username = "blue:drain";
          cluster = "blue";
          namespace = "idr-enrollment";
        };
        systemd.service.unitConfig.ConditionPathExists = "${pki}/controller.key";
        idr.kubernetes-drain-controller = {
          api = api "controller";
          username = "blue:drain";
          storageClasses.portable = "fixture.csi.test";
          managedDaemonSets."default/helper".hostPaths.state = "/run/helper";
          kubevirtNamespaces = lib.optional infra "default";
          managedInfrastructure = lib.mkIf infra {
            "default/virt-handler" = {
              kind = "virt-handler";
              serviceAccount = "kubevirt-handler";
              deviceResources = ["devices.kubevirt.io/kvm" "devices.kubevirt.io/tun" "devices.kubevirt.io/vhost-net" "test.idr/edu" "test.idr/absent"];
              hostPaths = {
                libvirt-runtimes = "/var/run/kubevirt-libvirt-runtimes";
                virt-share-dir = "/var/run/kubevirt";
                virt-private-dir = "/var/run/kubevirt-private";
                kubelet-pods = "/var/lib/kubelet/pods";
                kubelet = "/var/lib/kubelet";
                node-labeller = "/var/lib/kubevirt-node-labeller";
                idr-pci = "/run/idr-kubevirt-pci";
              };
            };
            "default/csi-rbd-nodeplugin" = {
              kind = "csi";
              driver = "rbd.csi.ceph.com";
              serviceAccount = "csi-rbd-nodeplugin";
              hostPaths = {
                socket-dir = "/var/lib/kubelet/plugins/rbd.csi.ceph.com";
                registration-dir = "/var/lib/kubelet/plugins_registry";
                mountpoint-dir = "/var/lib/kubelet/pods";
                host-dev = "/dev";
              };
            };
          };
          serving = leaf "api";
          port = 9444;
          inherit (config.system.services.controller.idr.kubernetes-enrollment-reader) bindingCommand;
        };
      };
      systemd.services.store = lib.mkIf control {
        wantedBy = ["multi-user.target"];
        serviceConfig = {
          Type = "notify";
          ExecStart = "${pkgs.etcd}/bin/etcd --data-dir=/var/lib/etcd";
        };
      };
      systemd.services.manager = lib.mkIf control {
        serviceConfig.ExecStart = "${bin}/kube-controller-manager --kubeconfig=/etc/admin --authentication-kubeconfig=/etc/admin --authorization-kubeconfig=/etc/admin --controllers=daemonset-controller,replicaset-controller,deployment-controller --leader-elect=false";
      };
      systemd.services.scheduler = lib.mkIf control {
        serviceConfig.ExecStart = "${bin}/kube-scheduler --kubeconfig=/etc/admin --authentication-kubeconfig=/etc/admin --authorization-kubeconfig=/etc/admin --leader-elect=false";
      };
      systemd.services.api = lib.mkIf control {
        serviceConfig.ExecStart = lib.concatStringsSep " " [
          "${bin}/kube-apiserver"
          (lib.optionalString infra "--allow-privileged=true")
          "--etcd-servers=http://127.0.0.1:2379"
          "--advertise-address=${ip name}"
          "--service-cluster-ip-range=10.96.0.0/16"
          "--authorization-mode=Node,RBAC"
          "--enable-admission-plugins=NodeRestriction"
          "--client-ca-file=${pki}/ca.crt"
          "--tls-cert-file=${pki}/api.crt"
          "--tls-private-key-file=${pki}/api.key"
          "--service-account-issuer=https://api.test"
          "--service-account-signing-key-file=${pki}/sa.key"
          "--service-account-key-file=${pki}/sa.key"
        ];
      };
    };
    # Exercise the two waits with the worker's own alert group, on
    # the samples that drain.py checks on the worker.
    monitoring = {config, ...}: let
      rules = config.system.services.pool.idr.telemetry.alerts.idr-kubernetes-worker.rules;
      sample = metric: extra: values: {
        series = ''idr_kubernetes_worker_${metric}{source="pool",machine="west"${extra}}'';
        inherit values;
      };
      expected = alertname: extra: eval_time: firing: {
        inherit alertname eval_time;
        exp_alerts = lib.optional firing {
          exp_labels =
            {
              source = "pool";
              machine = "west";
            }
            // extra;
          exp_annotations.summary = lib.replaceStrings ["{{ $labels.source }}" "{{ $labels.machine }}"] ["pool" "west"] rules.${alertname}.annotations.summary;
        };
      };
      pending = expected "IdrKubernetesWorkerBundlePending" {};
      failed = expected "IdrKubernetesWorkerMaintenanceFailed" {result = "failed";};
    in {
      imports = [(lib.modules.importApply ../../telemetry/checks/collector.nix {inherit top;})];
      system.services.pool.idr.telemetry.alerts.idr-kubernetes-worker.tests = [
        {
          interval = "1m";
          input_series = [
            (sample "bundle_selected" "" "0x120 1x5")
            (sample "maintenance_result" '',result="failed"'' "0x114 1 stale")
          ];
          alert_rule_test = [
            (pending "119m" false)
            (failed "119m" false)
            (pending "120m" true)
            (failed "120m" true)
            (pending "121m" false)
            (failed "121m" false)
          ];
        }
      ];
      specialisation = lib.genAttrs ["async" "bounded"] (_: {
        configuration.system.services.sibling.idr.kubernetes-drain.rolling.bundle =
          lib.mkForce (pkgs.runCommand "rebuilt-budget" {} "cp -r ${bundle 42} $out");
      });
    };
    scenario = name: scripts: let
      machine = role: {
        imports = [(host (name == "kubernetes-drain-infrastructure") role)];
        specialisation.parallel.configuration = lib.mkIf (name == "kubernetes-drain-recovery" && role == "east") {
          system.services.controller.idr.kubernetes-drain-controller.maxConcurrentTurns = 2;
        };
        specialisation.retiring.configuration = lib.mkIf (name == "kubernetes-drain-recovery") {
          idr.kubernetes-drain.retire.pool = [(node role)];
          # The publisher needs the kubelet.
          idr.kubernetes-drain.postRecoveryUnits = lib.mkForce [];
        };
      };
    in
      pkgs.testers.runNixOSTest {
        inherit name;
        nodes = {
          east = machine "east";
          west.imports = [(machine "west")] ++ lib.optional (name == "kubernetes-drain") monitoring;
        };
        testScript = lib.concatMapStringsSep "\n" builtins.readFile ([./fixture.py] ++ scripts);
      };
  in {
    checks = {
      kubernetes-drain = scenario "kubernetes-drain" [./drain.py];
      kubernetes-drain-infrastructure = scenario "kubernetes-drain-infrastructure" [./infrastructure.py];
      kubernetes-drain-recovery = scenario "kubernetes-drain-recovery" [./recovery.py];
      kubernetes-drain-daemons = scenario "kubernetes-drain-daemons" [./volumes.py ./daemons.py];
    };
  };
}
