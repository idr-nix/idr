{lib}: let
  inherit (lib) types mkOption;
  address = types.strMatching "[[:xdigit:]]{4}:[[:xdigit:]]{2}:[01][[:xdigit:]]\\.[0-7]";
  id = types.strMatching "[[:xdigit:]]{4}";
  optional = type: description:
    mkOption {
      type = types.nullOr type;
      default = null;
      inherit description;
    };
  device = types.submodule {
    options = {
      address = mkOption {
        type = address;
        apply = lib.toLower;
        description = "PCI domain, bus, slot and function.";
      };
      vendorId = optional id "Expected four-digit hexadecimal PCI vendor ID.";
      deviceId = optional id "Expected four-digit hexadecimal PCI device ID.";
      driver = mkOption {
        type = types.enum ["host" "vfio-pci"];
        default = "host";
        description = "Reserve ownership with the host driver, or bind to VFIO for passthrough.";
      };
      bindOnlyDevices = mkOption {
        type = types.listOf address;
        apply = map lib.toLower;
        default = [];
        description = "Companion functions to bind to VFIO without assigning them individually to the guest.";
      };
      deviceNodes = mkOption {
        type = types.attrsOf (types.enum ["r" "w" "rw"]);
        default = {};
        description = "Native driver device paths or udev symlinks and the permitted access.";
      };
      managePermissions = lib.mkEnableOption "POSIX ACL grants on native driver device nodes";
      required = mkOption {
        type = types.bool;
        default = true;
        description = "Require the device before starting consumers and completing deployment.";
      };
      onChange = mkOption {
        type = types.enum ["none" "reload" "restart"];
        default = "none";
        description = "Action on a running consumer when access changes. Changes to private mounts or group membership require restart.";
      };
      onLoss = mkOption {
        type = types.enum ["continue" "stop"];
        default = "continue";
        description = "Keep consumers running on device loss or stop them until recovery.";
      };
    };
  };
  service = {
    _class = "service";
    options.services = services;
    options.idr.pci = {
      devices = mkOption {
        type = types.attrsOf types.deferredModule;
        default = {};
        description = "Claim named devices. Define the machine's idr.pci.devices settings here or use an empty set to claim an existing definition.";
      };
      owner = optional types.nonEmptyStr "Shared PCI owner. Defaults to the effective service or slice name.";
      vfioMknod = lib.mkEnableOption "creation of device nodes for the assigned VFIO control, groups and device files";
      scope = mkOption {
        type = types.enum ["service" "slice"];
        default = "service";
        description = "Apply device access rules to the service and selected helpers or to their shared slice.";
      };
      units = mkOption {
        type = types.listOf types.nonEmptyStr;
        default = [];
        description = "Helper services sharing this claim, by relative name.";
      };
    };
  };
  services = mkOption {
    type = types.attrsOf (types.submoduleWith {
      class = "service";
      modules = [service];
    });
  };
in {
  system.services = services;
  idr.pci = {
    devices = mkOption {
      type = types.attrsOf device;
      default = {};
      description = "PCI functions available on this machine. Unclaimed devices retain the selected driver.";
    };
    consumers = mkOption {
      type = types.attrsOf (types.listOf types.str);
      default = {};
      internal = true;
      description = "Claims made by host units outside the modular service tree.";
    };
    drainTriggers = mkOption {
      type = types.attrsOf (types.listOf types.str);
      internal = true;
      description = "Device grants whose replacement requires checking the outgoing service.";
    };
  };
}
