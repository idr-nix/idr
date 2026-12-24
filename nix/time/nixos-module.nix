top: {
  config,
  lib,
  options,
  pkgs,
  ...
}: let
  inherit (lib) mkOption types;
  inherit (top.idr-lib) isIPv4 isIPv6;
  guest = config.idr.microvmGuest.enable or false;
  # A lease can change the sources at runtime. Only a name in the
  # machine's configuration can grant the clock an upstream resolver.
  hasUplinkNames = lib.any (link:
    link.enable
    && lib.any (server: server != "" && !(isIPv4 server || isIPv6 server))
    (link.ntp ++ lib.toList (link.networkConfig.NTP or [])))
  (lib.attrValues config.systemd.network.networks);
  services = mkOption {
    type = types.attrsOf (types.submoduleWith {
      class = "service";
      modules = [
        ({
          config,
          options,
          ...
        }: {
          options.services = services;
          config = lib.optionalAttrs (options ? idr.time.setClock) {
            idr.time.hostClock = lib.mkDefault guest;
            idr.time.managed = true;
            idr.network.dns.upstream = lib.mkIf (config.idr.time.uplink && hasUplinkNames) (lib.mkDefault "physical");
          };
        })
      ];
    });
  };
  instances = lib.listToAttrs (top.idr-lib.concatMapServices (name: service:
    lib.optional (service ? idr.time.setClock) (lib.nameValuePair name service))
  config.system.services);
  owners = lib.attrNames (lib.filterAttrs (_: s: s.idr.time.setClock) instances);
  usesUplink = lib.any (s: s.idr.time.uplink) (lib.attrValues instances);
  physical = config.idr.network.physical.units;
  netif =
    if physical.enabled
    then "/run/idr-physical/netif"
    else "/run/systemd/netif";
  networkd =
    if physical.enabled
    then "idr-physical-networkd.service"
    else "systemd-networkd.service";
  needsPersistence = lib.filterAttrs (_: s: !(s.idr ? dataDirs.default)) instances;
in {
  key = toString ./nixos-module.nix;
  imports = [top.self.modules.nixos.systemd];
  options.system.services = services;

  config = lib.mkMerge [
    {
      assertions =
        lib.mapAttrsToList (name: s: {
          assertion = !s.idr.time.hostClock || guest;
          message = "Time service ${name} can use idr.time.hostClock only in an IDR MicroVM guest.";
        })
        instances;
    }
    (lib.mkIf (owners != []) {
      assertions = [
        {
          assertion = lib.length owners == 1;
          message = "Only one time service can set the machine's clock. Set idr.time.setClock = false on all but one of ${lib.concatStringsSep ", " owners}.";
        }
        {
          assertion = !(config.services.timesyncd.enable || config.services.chrony.enable || config.services.ntp.enable || config.services.ntpd-rs.enable || config.services.openntpd.enable);
          message = "Disable the other NTP client on this machine, or set idr.time.setClock = false on ${lib.head owners}.";
        }
      ];
      services.timesyncd.enable = lib.mkDefault false;
      systemd.services.systemd-timedated.environment.SYSTEMD_TIMEDATED_NTP_SERVICES = lib.mkDefault "${lib.head owners}.service";
    })
    (lib.optionalAttrs (options ? environment.persistence) (lib.mkIf (needsPersistence != {} && (config.idr.preset.impermanence.enable or false)) {
      environment.persistence.${config.idr.preset.impermanence.persistDir}.directories =
        lib.mapAttrsToList (_: s: s.idr.stateDirectories.default) needsPersistence;
    }))
    (lib.optionalAttrs (options ? idr.network) {
      idr.network.namespaces = lib.concatMapAttrs (name: s:
        lib.optionalAttrs (s.idr.network.join == name) {${name} = {};})
      instances;
      # Physical networkd has its own view of the links, including DHCP
      # renewals that change the time servers but leave the address alone.
      systemd.services.idr-time-uplink = lib.mkIf usesUplink (physical.service {
        description = "Read the uplinks' time servers";
        wantedBy = ["multi-user.target"];
        after = [networkd];
        serviceConfig = top.idr-lib.hardening.network {
          Type = "oneshot";
          ExecCondition = "${pkgs.coreutils}/bin/test -e /run/systemd/netif/state";
          ExecStart = pkgs.writers.writeNu "idr-time-uplink" ''
            let links = (^${config.systemd.package}/bin/networkctl --json=short status | from json).Interfaces
            let servers = $links | each {|link| $link.NTP? | default [] } | flatten
              | each {|server| $server.AddressString? | default { $server.Server } } | uniq | sort
            let path = "/run/idr-ntp-links/servers.json"
            let state = {version: 1, state: $servers}
            if (not ($path | path exists)) or (open $path) != $state {
              $state | to json -r | save --force --raw $"($path).tmp"
              mv --force $"($path).tmp" $path
            }
          '';
          BindReadOnlyPaths = lib.optional physical.enabled ["${netif}:/run/systemd/netif"];
          RuntimeDirectory = "idr-ntp-links";
          RuntimeDirectoryPreserve = true;
          UMask = "0022";
        };
      });
      systemd.paths.idr-time-uplink = lib.mkIf usesUplink {
        wantedBy = ["multi-user.target"];
        pathConfig.PathChanged = "${netif}/state";
      };
      systemd.timers.idr-time-uplink = lib.mkIf usesUplink {
        wantedBy = ["timers.target"];
        timerConfig.OnUnitInactiveSec = "5min";
      };
    })
  ];
}
