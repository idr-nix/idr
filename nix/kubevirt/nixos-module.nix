top: {
  config,
  lib,
  pkgs,
  ...
}: let
  workers = top.idr-lib.concatMapServices (_: service:
    lib.optional (service.idr ? kubevirt) service)
  config.system.services;
  isolated = worker: worker.idr ? kubernetes-node && worker.idr.kubernetes-node.isolation == "userNamespace";
  devices = pkgs.writers.writeNu "kubevirt-devices" (builtins.readFile ./devices.nu);
  paths = import ./paths.nix;
  vfio = worker:
    lib.filter (d: d.driver == "vfio-pci")
    (map (name: config.idr.pci.devices.${name}) (lib.attrNames worker.idr.pci.devices));
  addresses = worker: map (d: d.address) (vfio worker);
  # These links resolve independently of the handler's filtered bus directory.
  view = worker:
    pkgs.linkFarm "kubevirt-pci" (map (address: {
      name = address;
      path = "/sys/bus/pci/drivers/vfio-pci/${address}";
    }) (addresses worker));
  nodes = worker: ["kvm" "net/tun" "vhost-net"] ++ worker.idr.kubevirt.devices;
  host = worker: let
    inherit (worker.services) containerd kubelet;
    parent = "${worker.systemd.unitName}.service";
    bindings = ["${view worker}:${paths.idr-pci}"];
  in {
    ${containerd.systemd.unitName} = {
      path = [pkgs.coreutils];
      wants = [parent];
      after = [parent];
      serviceConfig = {
        BindReadOnlyPaths = bindings;
        ExecStartPre =
          lib.optional (vfio worker != []) "${pkgs.systemd}/bin/systemctl is-active --quiet ${parent}"
          ++ [(lib.escapeShellArgs ([devices "verify-create" (builtins.dirOf containerd.idr.containerd.paths.state)] ++ addresses worker))];
      };
    };
    ${kubelet.systemd.unitName}.serviceConfig.BindReadOnlyPaths = bindings;
  };
  private = worker: let
    unit = worker.systemd.unitName;
    node = worker.idr.kubernetes-node;
    namespaces = "${node.namespacesUnit}.service";
    settings = pkgs.writeText "kubevirt-devices.json" (builtins.toJSON {
      ids = "/run/idr-kubernetes-runtime/${unit}/ids.json";
      directory = "/run/idr-worker-devices/${unit}";
      runtime = node.runtimeFile;
      nodes = nodes worker;
      addresses = addresses worker;
    });
    tools = [pkgs.coreutils pkgs.findutils pkgs.util-linux];
  in {
    "${unit}-kubevirt" = {
      description = "Private device nodes for the KubeVirt guests of ${unit}";
      requires = ["${unit}-ids.service"];
      after = ["${unit}-ids.service" "${unit}.service" "idr-pci-apply.service"];
      before = [namespaces];
      requiredBy = [namespaces];
      partOf = [namespaces];
      # Other devices change the worker's layout, which restarts both units
      # after a drain. An update of this script alone interrupts nothing.
      restartIfChanged = false;
      path = tools;
      unitConfig.AssertPathExists = lib.mkIf (worker.idr.pci.devices != {}) ["/run/idr-pci/ready/${unit}"];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = "${devices} prepare ${settings}";
        ExecStop = "${devices} clear ${settings}";
      };
    };
    ${worker.services.containerd.systemd.unitName} = {
      path = tools;
      serviceConfig.ExecStartPre = ["${devices} verify ${settings}"];
    };
  };
in {
  options.system.services = let
    services = lib.mkOption {
      type = lib.types.attrsOf (lib.types.submoduleWith {
        class = "service";
        modules = [
          ({
            config,
            options,
            ...
          }: {
            options.services = services;
            config = lib.optionalAttrs (options.idr ? kubevirt && options.idr ? kubernetes-node) {
              idr.kubernetes-node = lib.mkIf (isolated config) {
                deviceNodes = nodes config ++ map (address: "vfio:${address}") (addresses config);
                binds = [
                  {
                    source = view config;
                    target = paths.idr-pci;
                    readOnly = true;
                  }
                ];
              };
            };
          })
        ];
      });
    };
  in
    services;
  config = {
    boot.kernelModules = lib.optionals (workers != []) (["tun" "vhost_net"] ++ lib.optional (lib.any (w: lib.elem "vhost-vsock" w.idr.kubevirt.devices) workers) "vhost_vsock");
    systemd = {
      slices = lib.listToAttrs (map (worker: lib.nameValuePair worker.idr.slice.name {after = ["systemd-modules-load.service"];}) workers);
      services = lib.mkMerge (map (worker:
        if isolated worker
        then private worker
        else host worker)
      workers);
    };
  };
}
