top: {
  config,
  pkgs,
  lib,
  ...
}: {
  key = toString ./nixos-module.nix;

  options.idr.qemu.networkPrefix = lib.mkOption {
    description = ''
      ULA /48 prefix for local QEMU networking, as fdxx:xxxx:xxxx without a prefix length.
    '';
    type = lib.types.strMatching "fd[0-9a-f]{2}(:[0-9a-f]{4}){2}";
    default = "fd3e:aacc:e60e";
  };

  options.idr.qemu-host.enable = lib.mkOption {
    description = ''
      Whether to configure a shared IPv6 bridge for local QEMU machines.
    '';
    type = lib.types.bool;
    default = false;
  };

  config = lib.mkIf config.idr.qemu-host.enable {
    systemd.network = {
      enable = true;
      netdevs."40-idr0".netdevConfig = {
        Kind = "bridge";
        Name = "idr0";
      };
      networks."40-idr0" = {
        matchConfig.Name = "idr0";
        address = ["${config.idr.qemu.networkPrefix}::1/48"];
        linkConfig.RequiredForOnline = false;
        networkConfig = {
          ConfigureWithoutCarrier = true;
          DHCP = "no";
          LinkLocalAddressing = "ipv6";
          IPv6AcceptRA = false;
        };
      };
    };

    environment.etc."qemu/bridge.conf".text = "allow idr0";

    security.wrappers.qemu-bridge-helper = {
      enable = true;
      capabilities = lib.mkDefault "cap_net_admin+ep";
      owner = "root";
      group = "root";
      source = lib.mkDefault "${pkgs.qemu}/libexec/qemu-bridge-helper";
    };
  };
}
