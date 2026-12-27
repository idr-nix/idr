{
  spaces,
  members,
  resolve,
  ...
}: {
  config,
  lib,
  pkgs,
  utils,
  options,
  ...
}: let
  cfg = config.idr.network;
  inherit (utils.systemdUtils.network.units) networkToUnit netdevToUnit;
  hostDevices = lib.attrValues cfg.interfaces;
  macs = map (d: lib.toLower d.match.macAddress) (lib.filter (d: d.match.macAddress != null) hostDevices);
  inSpace = name: lib.filter (d: resolve d.namespace == name) hostDevices;
  managers = lib.filterAttrs (name: s: !s.host && (s.networkd.networks != {} || s.networkd.netdevs != {} || inSpace name != [])) spaces;
  active = lib.intersectAttrs members managers;
  unitName = name: "idr-network-manager-${builtins.substring 0 16 (builtins.hashString "sha256" name)}";
  units = ext: render: definitions:
    lib.mapAttrs' (key: d:
      lib.nameValuePair "${key}.${ext}" (pkgs.writeText "idr-${ext}" (render d))) (lib.filterAttrs (_: d: d.enable) definitions);
  configuration = name: s: let
    devs = units "netdev" netdevToUnit s.networkd.netdevs;
    networks = units "network" networkToUnit s.networkd.networks;
    defaults = lib.listToAttrs (map (d:
      lib.nameValuePair "90-idr-${d.name}.network" (pkgs.writeText "idr-device.network" ''
        [Match]
        Name=${d.name}
        [Network]
        ConfigureWithoutCarrier=yes
        ${
          # Detection never finishes without carrier, and services wait for
          # these addresses.
          lib.concatMapStrings (addr: ''
            [Address]
            Address=${addr}
            DuplicateAddressDetection=none
          '')
          d.addresses
        }
      '')) (inSpace name));
    unmanaged = pkgs.writeText "idr-internal.network" ''
      [Match]
      Name=lo idr-* idrp* idrn* idrv*
      [Link]
      Unmanaged=yes
    '';
    dir = pkgs.linkFarm "idr-network-units" (defaults // networks // devs // {"00-idr-internal.network" = unmanaged;});
    unit = unitName name;
    runtime = "/run/${unit}";
    sync = "+${pkgs.rsync}/bin/rsync -a --delete /etc/idr-network/networkd/${unit}/ ${runtime}/network/";
    settings = pkgs.writeText "idr-networkd.conf" ''
      [Network]
      ManageForeignRoutes=no
      ManageForeignNextHops=no
      ManageForeignRoutingPolicyRules=no
    '';
  in {
    environment.etc."idr-network/networkd/${unit}".source = dir;
    systemd.services.${unit} = {
      # Provider membership depends on systemd service enablement.
      enable = members ? ${name};
      description = "Configure interfaces in ${name}";
      before = ["idr-network-commit.service"];
      wantedBy = ["multi-user.target"];
      after = ["idr-network-prepare.service"];
      wants = ["idr-network-prepare.service"];
      stopIfChanged = false;
      reloadTriggers = [dir];
      restartTriggers = lib.optionals (devs != {}) (["netdev-v2"] ++ lib.attrValues devs);
      environment.DBUS_SYSTEM_BUS_ADDRESS = "unix:path=/run/systemd/netif/bus";
      serviceConfig = {
        Type = "notify-reload";
        User = "systemd-network";
        # Udev runs in root. With a writable sysfs, networkd waits for
        # udev initialization events which do not arrive in this namespace.
        ReadOnlyPaths = ["/sys"];
        NetworkNamespacePath = s.path;
        RuntimeDirectory = ["${unit}/netif" "${unit}/network" "${unit}/empty"];
        RuntimeDirectoryPreserve = "yes";
        BindPaths = ["${runtime}/netif:/run/systemd/netif"];
        BindReadOnlyPaths = [
          "${runtime}/network:/etc/systemd/network"
          "${runtime}/empty:/run/systemd/network"
          "${settings}:/etc/systemd/networkd.conf"
        ];
        AmbientCapabilities = ["CAP_NET_ADMIN" "CAP_NET_RAW" "CAP_NET_BIND_SERVICE" "CAP_NET_BROADCAST"];
        ExecStart = "${config.systemd.package}/lib/systemd/systemd-networkd";
        ExecStartPre = sync;
        ExecReload = [sync "${pkgs.coreutils}/bin/kill -HUP $MAINPID"];
        RestartKillSignal = "SIGUSR2";
        Restart = "on-failure";
        FileDescriptorStoreMax = 512;
      };
    };
  };
in {
  config = lib.mkIf cfg.enable (lib.mkMerge [
    {
      environment.etc = lib.concatMapAttrs (name: s: (configuration name s).environment.etc) active;
      systemd.services = lib.concatMapAttrs (name: s: (configuration name s).systemd.services) managers;
      boot.kernelModules = lib.unique (map (d: d.kind) (lib.filter (d: d.kind != "dedicated") hostDevices));
      systemd.network.networks."00-idr-network-links" = lib.mkIf config.systemd.network.enable {
        matchConfig.Name = "idr-local idr-dns idrn* idrp* idrv* idr-root idr-physical";
        linkConfig.Unmanaged = true;
      };
      services.udev.extraRules =
        lib.concatMapStrings (mac: ''
          ACTION=="add", SUBSYSTEM=="net", ATTR{address}=="${mac}", ENV{ID_NET_MANAGED_BY}="io.idr.Network"
        '')
        macs;
    }
    (lib.optionalAttrs (options ? idr.telemetry) {
      idr.telemetry.sources.network.units = map (name: "${unitName name}.service") (lib.attrNames managers);
    })
  ]);
}
