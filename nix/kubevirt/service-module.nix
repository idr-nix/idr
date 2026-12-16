top: {
  config,
  options,
  lib,
  systemdPackage,
  ...
}: let
  pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
  unit = config.systemd.unitName;
  isolated = options.idr ? kubernetes-node && config.idr.kubernetes-node.isolation == "userNamespace";
  paths = removeAttrs (import ./paths.nix) ["kubelet" "kubelet-pods" "idr-pci"];
  directories =
    lib.mapAttrs (name: path: {
      source = "/run/idr-kubevirt/${unit}/${name}";
      target = lib.replaceStrings ["/var/run/"] ["/run/"] path;
      # The handler mounts container disks here for the launchers.
      shared = name == "virt-share-dir";
    })
    paths;
  mounts = lib.mapAttrs' (name: directory:
    lib.nameValuePair "${unit}-kv-${name}" {
      inherit (directory) source target;
      create = {
        enable = true;
        group = "root";
        mode = "0755";
        defaultAcl = false;
      };
      propagation =
        if directory.shared
        then "bidirectional"
        else "receive";
    })
  directories;
  # Only the runtime of a host worker creates device nodes itself.
  access =
    if isolated
    then "rw"
    else "rwm";
in {
  options.idr.kubevirt = {
    filesystemHotplug = lib.mkEnableOption "host visibility of this worker's kubelet mounts for filesystem hotplug. Workers with userNamespace isolation support it without this";
    devices = lib.mkOption {
      type = lib.types.listOf (lib.types.enum ["sev" "vhost-vsock"]);
      default = [];
      description = "Further devices in /dev for guests with AMD SEV or VSOCK. Drain the worker before a change.";
    };
  };
  config = lib.mkMerge [
    {
      idr.slice = {
        enable = true;
        settings = {
          DevicePolicy = "closed";
          # KubeVirt changes the mode of /dev/sev wherever it exists. The runtime
          # may therefore create a private node, which guests can open only if
          # `devices` lists it.
          DeviceAllow = map (device: "${device} ${access}") (["/dev/kvm" "/dev/net/tun" "/dev/vhost-net"] ++ map (name: "/dev/${name}") config.idr.kubevirt.devices) ++ lib.optionals (!isolated) ["/dev/kmsg r" "/dev/sev m"];
        };
      };
      idr.pci = {
        scope = "slice";
        vfioMknod = !isolated;
      };
      services.containerd.idr.containerd.images."k8s.io" = top.self.packages.${systemdPackage.stdenv.hostPlatform.system}.kubevirt-images.images;
    }
    (lib.mkIf (!isolated) {
      services.containerd.idr.sharedMounts = mounts;
      services.kubelet.idr.sharedMounts =
        mounts
        // lib.optionalAttrs config.idr.kubevirt.filesystemHotplug {
          "${config.services.kubelet.systemd.unitName}-pods".scope = "host";
        };
    })
    (lib.mkIf isolated {
      # The handler sets the locked memory limit of each guest. In a user
      # namespace it can only lower the limit that the runtime passes on.
      services.containerd.systemd.service.serviceConfig.LimitMEMLOCK = lib.mkDefault "infinity";
    })
    (lib.optionalAttrs (options.idr ? kubernetes-node) {
      idr.kubernetes-node.binds = lib.mkIf isolated (lib.mapAttrsToList (_: directory: directory // {create = true;}) directories);
    })
    (lib.optionalAttrs (options.idr ? kubernetes-drain.capabilities) {
      # Static: the device grants are configuration, and a passing fault must
      # not take the handler away from running guests.
      idr.kubernetes-drain.capabilities.kubevirt = [(lib.getExe' pkgs.coreutils "echo") "enabled"];
    })
  ];
}
