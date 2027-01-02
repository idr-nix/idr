top: {
  config,
  options,
  pkgs,
  lib,
  ...
}: let
  prefixes = [
    config.idr.qemu.networkPrefix
    (top.idr-lib.lab.networkPrefix config.idr.qemu.networkPrefix)
  ];
in {
  key = toString ./nixos-module.nix;

  options.idr.qemu.networkPrefix = lib.mkOption {
    description = ''
      ULA /48 prefix for local QEMU networking, as fdxx:xxxx:xxxx without a prefix length.
      Lab VMs get a second network, which is derived from this one.
    '';
    type = top.idr-lib.types.ulaPrefix;
    default = "fd3e:aacc:e60e";
    apply = prefix:
      if top.idr-lib.lab.enable
      then top.idr-lib.lab.networkPrefix prefix
      else prefix;
  };

  options.idr.qemu-host.enable = lib.mkOption {
    description = ''
      Whether to configure a shared IPv6 bridge for local QEMU machines.
    '';
    type = lib.types.bool;
    default = false;
  };

  config = lib.mkMerge [
    (lib.mkIf config.idr.qemu-host.enable {
      systemd.network = {
        enable = true;
        netdevs."40-idr0".netdevConfig = {
          Kind = "bridge";
          Name = "idr0";
        };
        networks."40-idr0" = {
          matchConfig.Name = "idr0";
          address = map (prefix: "${prefix}::1/48") prefixes;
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

      # Where bridged packets pass the host's firewall, as with br_netfilter,
      # the VMs still reach each other.
      networking.firewall.extraForwardRules = lib.mkIf (config.networking.nftables.enable && config.networking.firewall.filterForward) ''
        iifname "idr0" oifname "idr0" accept
      '';
    })
    # A gateway that the host selects for its own traffic does not take the
    # VMs' networks from the bridge.
    (lib.optionalAttrs (options ? idr.network.namespaces) (lib.mkIf (config.idr.qemu-host.enable && config.idr.network.enable) {
      idr.network.namespaces.root.mainTablePrefixes = map (prefix: "${prefix}::/48") prefixes;
    }))
  ];
}
