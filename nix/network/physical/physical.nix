top: {
  config,
  lib,
  options,
  pkgs,
  ...
}: let
  cfg = config.idr.network.physical;
  units = import ./units.nix {inherit config lib;};
  inherit (top.idr-lib) hardening;
  # systemd's own network daemons run as their static upstream users.
  networkDaemon = serviceConfig:
    hardening.network ({
        DynamicUser = false;
        UMask = "0022";
        SystemCallFilter = ["@system-service"];
      }
      // serviceConfig);
  # Assign virtual links used as uplink layers to the same manager as
  # their lower interfaces. Unattached host bridges and tunnels stay in root.
  networkd = config.systemd.network;
  attached = lib.concatMap (network:
    lib.concatMap (field:
      network.${lib.toLower field} ++ lib.toList (network.networkConfig.${field} or []))
    ["Bond" "Bridge" "VLAN" "VRF" "MACVLAN" "IPVLAN" "MACVTAP" "VXLAN" "Tunnel" "Xfrm"]) (lib.attrValues networkd.networks);
  placement = lib.mapAttrs (name: dev: let
    default =
      if builtins.elem (dev.netdevConfig.Name or "") attached
      then "uplink"
      else "root";
  in
    cfg.netdevs.${name} or default)
  networkd.netdevs;
  moved = lib.filterAttrs (_: location: location != "root") placement;
  needsTun = lib.any (name: lib.elem networkd.netdevs.${name}.netdevConfig.Kind ["tun" "tap"]) (lib.attrNames moved);
  files = lib.filterAttrs (name: _: lib.hasSuffix ".network" name || (moved ? ${lib.removeSuffix ".netdev" name} && lib.hasSuffix ".netdev" name)) networkd.units;
  networkDirectory = pkgs.linkFarm "idr-physical-networks" (lib.mapAttrsToList (name: unit: {
      inherit name;
      path = "${unit.unit}/${name}";
    })
    files);
  netdevDirectory = pkgs.linkFarm "idr-physical-netdevs" (lib.mapAttrsToList (name: _: {
      inherit name;
      path = networkd.units."${name}.netdev".unit;
    })
    moved);
  # Bind a stable directory so the running daemon can reload new and removed
  # files. Keep /run/systemd/network visible for initrd and QEMU configuration.
  syncNetworks = "${pkgs.rsync}/bin/rsync -a --delete /etc/idr-physical-networks/ /run/idr-physical/network/";
  # The initrd may already have configured these bridges, VLANs or bonds.
  initrdNetdevs =
    pkgs.writeText "idr-physical-netdevs.json" (builtins.toJSON
      (lib.mapAttrsToList (unit: _: {inherit (networkd.netdevs.${unit}.netdevConfig) Name Kind;}) moved));
  # A .network with a broad match (including DHCP defaults) must leave the
  # IDR links to the namespace manager.
  unmanaged = {
    matchConfig.Name = "idrp* idr-root idr-physical";
    linkConfig.Unmanaged = true;
  };
  ip = lib.getExe' pkgs.iproute2 "ip";
  firewallUnit = "idr-physical-firewall.service";
  wireless = config.networking.wireless;
  autoSupplicant = wireless.enable && wireless.interfaces == [] && wireless.autoDetectInterfaces;
  moveUplink = pkgs.writeShellScript "idr-physical-uplink" ''
    set -eu
    excluded() {
      case "$1" in
        ${lib.optionalString (cfg.excludedInterfaces != [])
      "${lib.concatMapStringsSep "|" lib.escapeShellArg cfg.excludedInterfaces}) return 0 ;;"}
        *) return 1 ;;
      esac
    }

    interface=$1
    if excluded "$interface" || [ ! -e "/sys/class/net/$interface" ]; then
      exit 0
    fi
    ${config.systemd.package}/bin/udevadm wait --timeout=60 "/sys/class/net/$interface"

    radio_path="/sys/class/net/$interface/phy80211"
    links=("$interface")
    if [ -r "$radio_path/name" ]; then
      # The first request moves the entire radio. Collect the sibling links
      # while they are still visible to udev and live migration in root.
      links=()
      for phy in /sys/class/net/*/phy80211; do
        if [ "$phy" -ef "$radio_path" ]; then
          link=''${phy%/phy80211}
          links+=("''${link##*/}")
        fi
      done
    fi

    for link in "''${links[@]}"; do
      if ${ip} -n physical link show dev "$link" >/dev/null 2>&1; then
        echo "An interface named $link already exists in physical" >&2
        exit 1
      fi
    done
    ${ip} link set dev "$interface" down
    if [ -r "$radio_path/name" ]; then
      for link in "''${links[@]}"; do
        if ! excluded "$link"; then
          ${ip} link set dev "$link" group 4271
        fi
      done
      read -r radio < "$radio_path/name"
      ${lib.getExe pkgs.iw} phy "$radio" set netns name physical
      ${lib.optionalString autoSupplicant "${config.systemd.package}/bin/systemctl --no-block restart wpa_supplicant.service"}
    else
      ${ip} link set dev "$interface" group 4271 netns physical
    fi
    for link in "''${links[@]}"; do
      if ! excluded "$link"; then
        ${lib.getExe' pkgs.util-linux "nsenter"} --net=${units.path} \
          ${config.systemd.package}/lib/systemd/systemd-sysctl --prefix="/net/ipv4/conf/$link" \
          --prefix="/net/ipv4/neigh/$link" --prefix="/net/ipv6/conf/$link" \
          --prefix="/net/ipv6/neigh/$link"
      fi
    done
  '';
in {
  key = toString ./physical.nix;
  imports = [./exporters.nix (lib.modules.importApply ./firewall.nix top) (lib.modules.importApply ./management-ssh.nix top)];
  options.idr.network.physical = {
    units = lib.mkOption {
      type = lib.types.raw;
      readOnly = true;
      internal = true;
      default = units;
      description = "Systemd unit helpers for the physical network namespace.";
    };
    enable = lib.mkOption {
      type = lib.types.bool;
      default = (config.idr.network.enable or true) && !config.boot.isContainer && ((config.idr.preset.base.enable or false) || (config.idr.mesh.enable or false));
      defaultText = lib.literalMD "enabled with IDR networking on machines using the base preset or mesh";
      description = "Move hardware network interfaces into the physical namespace after initrd.";
    };
    liveMigration = lib.mkEnableOption "a one-time live handoff of existing hardware uplinks and running mesh tunnels into physical";
    excludedInterfaces = lib.mkOption {
      type = lib.types.listOf (lib.types.strMatching "[a-zA-Z0-9_.:-]{1,15}");
      default = [];
      description = "Interface names to skip during automatic uplink handling. A wireless interface still moves with its radio, but does not receive the physical uplink group.";
    };
    netdevs = lib.mkOption {
      type = lib.types.attrsOf (lib.types.enum ["root" "uplink" "private"]);
      default = {};
      description = "Placement of systemd.network.netdevs by unit name. Bond, bridge, VLAN and VRF masters referenced by .network files default to uplink. Private devices live in physical without accepting public traffic.";
    };
    uplinks = lib.mkOption {
      internal = true;
      readOnly = true;
      type = lib.types.listOf lib.types.str;
      default = lib.mapAttrsToList (name: _: networkd.netdevs.${name}.netdevConfig.Name) (lib.filterAttrs (_: location: location == "uplink") moved);
    };
  };

  config = lib.mkMerge [
    (lib.mkIf (cfg.enable && cfg.liveMigration) {
      # switch-to-configuration reaches this target before reloading running
      # units. Their ExecReload may already use the new namespace and policy.
      systemd.services.idr-physical-firewall = {
        requiredBy = ["sysinit-reactivation.target"];
        before = ["sysinit-reactivation.target"];
      };
      systemd.services.idr-physical-live-migration = {
        description = "Move existing uplinks into physical";
        wantedBy = ["multi-user.target" "idr-physical-networkd.service"];
        wants = lib.optional (config.idr.mesh.enable or false) "idr-mesh-netd.service";
        requires = [firewallUnit "idr-physical-networkd.service"];
        after = [firewallUnit "idr-physical-networkd.service"] ++ lib.optional (config.idr.mesh.enable or false) "idr-mesh-netd.service";
        restartIfChanged = false;
        unitConfig.ConditionPathExists = ["!/run/booted-system/etc/idr-physical-networks" "!/run/idr-physical/migrated"];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          ExecStart = pkgs.writers.writeNu "idr-physical-live-migration" ''
            for device in (glob /sys/class/net/*) {
              if ($device | path join device | path exists) or ($device | path join phy80211 name | path exists) {
                ^${config.systemd.package}/bin/systemctl start $"idr-physical-uplink@($device | path basename).service"
              }
            }
            ${lib.optionalString (config.idr.mesh.enable or false) ''
              # Attached namespaces take their settings from a template.
              for name in ((glob /etc/idr-mesh/settings/*.json | path parse | get stem) ++ (glob /run/idr-mesh-netns/idr-attached-* | path basename)) {
                if ($"/run/idr-mesh-netns/($name)/namespace" | path exists) {
                  ^/etc/idr-mesh/bin/idr-mesh ctl migrate-transport $name
                }
              }
            ''}
            touch /run/idr-physical/migrated
          '';
        };
      };
    })
    (lib.mkIf cfg.enable {
      assertions = [
        {
          assertion = lib.all (name: networkd.netdevs ? ${name}) (lib.attrNames cfg.netdevs);
          message = "idr.network.physical.netdevs keys must name configured systemd.network.netdevs.";
        }
      ];
      environment.etc =
        {
          "idr-physical-networks".source = networkDirectory;
        }
        // lib.mapAttrs' (name: _: lib.nameValuePair "systemd/network/${name}.netdev" {source = lib.mkForce "/dev/null";}) moved;
      boot.initrd.availableKernelModules = lib.mkIf config.boot.initrd.systemd.network.enable (let
        modules = {
          bridge = "bridge";
          bond = "bonding";
          vlan = "8021q";
          vrf = "vrf";
        };
      in
        lib.unique (lib.concatMap (unit: let
          kind = networkd.netdevs.${unit}.netdevConfig.Kind;
        in
          lib.optional (modules ? ${kind}) modules.${kind}) (lib.attrNames moved)));
      systemd.network.enable = true;
      boot.kernelModules = lib.optional needsTun "tun";
      networking.useNetworkd = true;
      systemd.network.networks."00-idr-physical-links" = unmanaged;
      systemd.services.idr-physical-netns = {
        description = "Physical network namespace";
        wantedBy = ["sysinit.target"];
        unitConfig.DefaultDependencies = false;
        after = ["systemd-remount-fs.service"];
        before = ["sysinit.target" "systemd-networkd.service"];
        restartIfChanged = false;
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          # Keep the pin across service and configuration changes.
          ExecStart = pkgs.writers.writeNu "idr-physical-netns" ''
            for dev in (open ${initrdNetdevs}) {
              if ($"/sys/class/net/($dev.Name)" | path exists) {
                let link = (^${ip} -j -d link show dev $dev.Name | from json | first)
                if $link.linkinfo?.info_kind? != $dev.Kind {
                  error make {msg: $"Unexpected device at ($dev.Name)"}
                }
                ^${ip} link delete dev $dev.Name
              }
            }
            mkdir /run/netns
            ^${pkgs.coreutils}/bin/install -d -m 0700 /run/idr-physical
            mkdir /run/idr-physical/network
            let pin = "/run/idr-physical/namespace"
            if ("${units.path}" | path exists --no-symlink) {
              if (^${pkgs.coreutils}/bin/readlink ${units.path} | str trim --right) != $pin {
                error make {msg: "Unrelated namespace at ${units.path}"}
              }
            } else {
              ^${pkgs.coreutils}/bin/ln -s $pin ${units.path}
            }
            if (^${pkgs.util-linux}/bin/mountpoint -q $pin | complete).exit_code != 0 {
              touch $pin
              ^${pkgs.util-linux}/bin/unshare $"--net=($pin)" ${pkgs.coreutils}/bin/true
            }
            ^${pkgs.util-linux}/bin/nsenter $"--net=($pin)" ${ip} link set lo up
          '';
        };
      };

      # Use the final udev name, including for NICs first seen by the initrd.
      services.udev.extraRules = ''
        ACTION!="add", GOTO="idr_physical_end"
        SUBSYSTEM!="net", GOTO="idr_physical_end"
        ${lib.optionalString (cfg.excludedInterfaces != []) ''
          ENV{.IDR_IFNAME}="$name"
          ENV{.IDR_IFNAME}==${builtins.toJSON (lib.concatStringsSep "|" cfg.excludedInterfaces)}, GOTO="idr_physical_end"
        ''}
        ${lib.concatMapStrings (d:
          lib.optionalString (d.match.macAddress != null) ''
            ATTR{address}=="${lib.toLower d.match.macAddress}", GOTO="idr_physical_end"
          '') (lib.attrValues (config.idr.network.interfaces or {}))}
        TEST!="device", ENV{DEVTYPE}!="wlan", GOTO="idr_physical_end"
        ENV{ID_NET_MANAGED_BY}="io.idr.Physical", TAG+="systemd", ENV{SYSTEMD_WANTS}+="idr-physical-uplink@$name.service"
        LABEL="idr_physical_end"
      '';
      systemd.services."idr-physical-uplink@" = {
        description = "Move uplink %I into the physical network namespace";
        after = [firewallUnit];
        requires = [firewallUnit];
        serviceConfig = {
          Type = "oneshot";
          # Udev and live migration can request separate interfaces on one radio.
          ExecStart = "${lib.getExe' pkgs.util-linux "flock"} /run/idr-physical/uplink.lock ${moveUplink} %i";
        };
      };
      systemd.services.wpa_supplicant = lib.mkIf autoSupplicant (units.service {});
      # The second resolver reads DNS learned by physical networkd (including
      # DHCP and RA) and exposes its own NSS socket and loopback stub.
      systemd.services.idr-physical-resolved = lib.mkIf config.services.resolved.enable (units.withHosts {
        description = "DNS for the physical network";
        wantedBy = ["multi-user.target"];
        wants = ["idr-physical-networkd.service"];
        after = ["idr-physical-networkd.service"];
        # Workloads resolve names through it as a deployment reloads them.
        stopIfChanged = false;
        reloadTriggers =
          [config.environment.etc."systemd/resolved.conf".source]
          ++ map (name: config.environment.etc."systemd/dns-delegate.d/${name}.dns-delegate".source) (lib.attrNames config.services.resolved.dnsDelegates);
        # Keep the physical resolver off the host's system bus.
        environment.DBUS_SYSTEM_BUS_ADDRESS = "unix:path=/run/systemd/resolve/bus";
        serviceConfig = networkDaemon {
          Type = "notify-reload";
          User = "systemd-resolve";
          ExecStart = "${config.systemd.package}/lib/systemd/systemd-resolved";
          AmbientCapabilities = ["CAP_NET_RAW" "CAP_NET_BIND_SERVICE" "CAP_SETPCAP"];
          RuntimeDirectory = "idr-physical/resolve";
          RuntimeDirectoryPreserve = "yes";
          BindPaths = ["/run/idr-physical/resolve:/run/systemd/resolve"];
          BindReadOnlyPaths = [
            "/run/idr-physical/netif:/run/systemd/netif"
          ];
          Restart = "on-failure";
        };
      });
      systemd.services.systemd-networkd-wait-online = lib.mkIf networkd.wait-online.enable (units.service {
        wants = ["idr-physical-networkd.service"];
        after = ["idr-physical-networkd.service"];
        serviceConfig.BindReadOnlyPaths = ["/run/idr-physical/netif:/run/systemd/netif"];
      });
      systemd.services.idr-physical-networkd = units.service {
        description = "Configure physical uplinks";
        wantedBy = ["multi-user.target"];
        after = [firewallUnit "idr-qemu-network.service"];
        requires = [firewallUnit];
        before = ["network.target"];
        stopIfChanged = false;
        reloadTriggers = [networkDirectory];
        restartTriggers = [netdevDirectory config.environment.etc."systemd/networkd.conf".source];
        environment.DBUS_SYSTEM_BUS_ADDRESS = "unix:path=/run/systemd/netif/bus";
        serviceConfig = networkDaemon {
          Type = "notify-reload";
          ExecStart = "${config.systemd.package}/lib/systemd/systemd-networkd";
          ExecStartPre = "+${syncNetworks}";
          ExecReload = ["+${syncNetworks}" "${pkgs.coreutils}/bin/kill -HUP $MAINPID"];
          # The next process does not see rules that this one made
          # (ManageForeignRoutingPolicyRules=no). Remove the withdrawn ones first.
          ExecStop = ["+${syncNetworks}" "-${config.systemd.package}/bin/networkctl reload"];
          RestartKillSignal = "SIGUSR2";
          FileDescriptorStoreMax = 512;
          Restart = "on-failure";
          User = "systemd-network";
          RuntimeDirectory = "idr-physical/netif";
          RuntimeDirectoryPreserve = "yes";
          BindPaths = ["/run/idr-physical/netif:/run/systemd/netif"] ++ lib.optional needsTun "/dev/net/tun";
          DeviceAllow = lib.optional needsTun "/dev/net/tun rw";
          BindReadOnlyPaths = ["/run/idr-physical/network:/etc/systemd/network"];
          ReadOnlyPaths = ["/sys"];
          AmbientCapabilities = ["CAP_NET_ADMIN" "CAP_NET_RAW" "CAP_NET_BIND_SERVICE" "CAP_NET_BROADCAST"];
          # networkd configures per-link sysctls and uses packet sockets for DHCP.
          ProtectKernelTunables = false;
          RestrictAddressFamilies = ["AF_UNIX" "AF_NETLINK" "AF_INET" "AF_INET6" "AF_PACKET"];
        };
      };
    })
    (lib.optionalAttrs (options ? idr.telemetry) (let
      networkUnits =
        lib.optionals networkd.enable ["systemd-networkd.service" "systemd-networkd-wait-online.service"]
        ++ lib.optional config.services.resolved.enable "systemd-resolved.service"
        # The units that the NixOS wireless module defines.
        ++ lib.optionals wireless.enable (
          if wireless.interfaces == []
          then ["wpa_supplicant.service"]
          else map (interface: "wpa_supplicant-${interface}.service") wireless.interfaces
        )
        ++ lib.optionals cfg.enable (["idr-physical-netns.service" "idr-physical-uplink@.service" "idr-physical-networkd.service"]
          ++ lib.optional cfg.liveMigration "idr-physical-live-migration.service"
          ++ lib.optional config.services.resolved.enable "idr-physical-resolved.service");
    in {
      idr.telemetry = {
        # Not private: the units of many sources run in it.
        namespaces = lib.mkIf cfg.enable {${units.path}.unit = "idr-physical-netns.service";};
        sources.network = lib.mkIf (networkUnits != []) {units = networkUnits;};
      };
    }))
  ];
}
