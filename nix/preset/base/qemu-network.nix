top: {
  config,
  lib,
  options,
  pkgs,
  ...
}: let
  services = import ./qemu/guest-services.nix {
    inherit lib;
    machineId = config.idr.preset.base.id;
    networkPrefix = config.idr.qemu.networkPrefix;
  };
  physical = config.idr.network.physical.units;
  manager =
    if physical.enabled
    then "idr-physical-networkd.service"
    else "systemd-networkd.service";
  # A local VM holds the machine's own secrets, and whatever it runs would use
  # them on the machine's behalf. Only the runner's credential tells the VM
  # from the machine, so the limit is set on the running system.
  egress = pkgs.writeText "idr-qemu-egress.nft" ''
    table inet idr_qemu_egress
    delete table inet idr_qemu_egress
    table inet idr_qemu_egress {
      chain leaving {
        type filter hook postrouting priority filter; policy accept;
        oifname "eno1" ip6 daddr { ${config.idr.qemu.networkPrefix}::/48, fe80::/10, ff02::/16 } accept
        oifname "eno1" counter drop
      }
    }
  '';
  limit = manager: {
    description = "Keep the traffic of a local VM inside its network";
    requiredBy = [manager];
    before = [manager];
    unitConfig = {
      DefaultDependencies = false;
      ConditionCredential = "idr.workspace-id";
    };
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = "${lib.getExe' pkgs.nftables "nft"} --file ${egress}";
    };
  };
in {
  # The host's bridge and its VMs share idr.qemu.networkPrefix.
  imports = [top.self.modules.nixos.qemu-host];

  config = lib.mkIf (config.idr.preset.base.enable && !config.boot.isContainer && config.systemd.network.enable) {
    idr = lib.optionalAttrs (options ? idr.telemetry) {
      telemetry.sources.network.units = ["idr-qemu-network.service" "idr-qemu-egress.service"] ++ lib.optional physical.enabled "idr-qemu-egress-root.service";
      telemetry.sources.ssh = lib.mkIf config.services.openssh.enable {units = ["idr-qemu-ssh.service"];};
    };
    boot.initrd.availableKernelModules = ["qemu_fw_cfg" "virtio_pci" "virtio_net"];

    systemd.services.idr-qemu-network = services.network;
    # Without the limit, the VM's interface gets no address.
    systemd.services.idr-qemu-egress = physical.service (limit manager);
    # A machine can keep the interface that is the VM's out of the physical
    # namespace.
    systemd.services.idr-qemu-egress-root = lib.mkIf physical.enabled (limit "systemd-networkd.service");
    # Keep the template stable for sessions that outlive socket activation.
    systemd.services."sshd@" = lib.mkIf config.services.openssh.enable {
      wants = ["idr-qemu-ssh.service"];
      after = ["idr-qemu-ssh.service"];
    };
    systemd.services.idr-qemu-ssh = lib.mkIf config.services.openssh.enable services.ssh;
    services.openssh.authorizedKeysFiles = lib.mkIf config.services.openssh.enable (
      lib.mkAfter ["/run/idr-qemu-ssh/%u"]
    );
    boot.initrd.systemd = lib.mkIf config.boot.initrd.enable {
      network.enable = lib.mkDefault true;
      services.idr-qemu-network = services.network;
      services.sshd = lib.mkIf config.boot.initrd.network.ssh.enable {
        unitConfig = {
          ConditionCredential = ["|!idr.workspace-id" "|!idr.qemu-ssh-key"];
          ConditionPathExistsGlob = "|/run/systemd/ask-password/ask.*";
        };
        serviceConfig.ImportCredential = ["idr.workspace-id" "idr.qemu-ssh-key"];
        preStart = lib.mkAfter ''
          if [[ -f "$CREDENTIALS_DIRECTORY/idr.workspace-id" && -f "$CREDENTIALS_DIRECTORY/idr.qemu-ssh-key" ]]; then
            printf '\nrestrict %s\n' "$(< "$CREDENTIALS_DIRECTORY/idr.qemu-ssh-key")" >> /etc/ssh/authorized_keys.d/root
          fi
        '';
      };
      paths.idr-qemu-unlock = lib.mkIf config.boot.initrd.network.ssh.enable {
        description = "Start local QEMU SSH when a disk needs unlocking";
        wantedBy = ["initrd.target"];
        unitConfig = {
          DefaultDependencies = false;
          ConditionCredential = ["idr.workspace-id" "idr.qemu-ssh-key"];
        };
        pathConfig = {
          PathExistsGlob = "/run/systemd/ask-password/ask.*";
          Unit = "sshd.service";
        };
      };
    };
  };
}
