# A RADOS gateway: a mesh service of its own that is a client of the cluster.
# Its options are those of its entity's section in the cluster's ceph.conf,
# as `settings."client.rgw.<id>"`.
top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkOption types;
  cfg = config.idr.ceph-rgw;
  inherit (systemdPackage.stdenv.hostPlatform) system;
  pkgs = top.inputs.nixpkgs.legacyPackages.${system};
  client = config.idr.ceph-client.${cfg.client};
  node = lib.getExe' (pkgs.callPackage ./programs {}) "idr-ceph-node";
  # The service manager names the unit after the service's full name.
  unit = baseNameOf (dirOf config.configData."rgw".path);
  runtime = "idr-ceph-rgw-${unit}";
  # The realm and zone that the gateway serves, when its section names them.
  section = client.settings.${client.entity} or {};
  site =
    if section ? rgw_realm && section ? rgw_zone
    then {
      realm = section.rgw_realm;
      zone = section.rgw_zone;
    }
    else null;
  zoned = pkgs.writers.writeNu "idr-ceph-rgw-zoned" ''
    # Waits up to a minute for the zone to be in the current period of its
    # realm, and fails if it is not: the unit then starts anew.
    def main [conf: string, entity: string, realm: string, zone: string] {
      let deadline = (date now) + 1min
      loop {
        let told = (^${lib.getExe' cfg.package "radosgw-admin"} -c $conf --name $entity --client-mount-timeout=20 period get --rgw-realm $realm | complete)
        let zones = if $told.exit_code == 0 {
          $told.stdout | from json | get period_map.zonegroups | each {|group| $group.zones | get name} | flatten
        } else {
          []
        }
        if $zone in $zones {
          return
        }
        if (date now) > $deadline {
          let why = if $told.exit_code == 0 { "" } else { $": ($told.stderr | str trim)" }
          error make {msg: $"The zone ($zone) is not in the current period of the realm ($realm) yet($why)"}
        }
        sleep 10sec
      }
    }
  '';
in {
  _class = "service";
  key = toString ./rgw.nix;
  imports = [(lib.modules.importApply ./client-options.nix top)];

  options.idr.ceph-rgw = {
    client = mkOption {
      type = types.str;
      example = "rgw-a";
      description = "The cluster's client that this gateway is: the name of the `clients.<name>.module` that the service imports. Its entity is named `client.rgw.<id>`.";
    };
    port = mkOption {
      type = types.port;
      readOnly = true;
      description = "The port that the gateway serves HTTP on, as its `rgw_frontends` says: the port that its peers' `inbound` names.";
    };
    package = mkOption {
      type = types.package;
      default = pkgs.ceph;
      defaultText = lib.literalExpression "pkgs.ceph";
      description = "The Ceph package.";
    };
  };

  config = {
    assertions = [
      {
        assertion = lib.hasPrefix "client.rgw." client.entity;
        message = "idr.ceph-rgw.client: the client's entity must be named client.rgw.<id>, not ${client.entity}.";
      }
    ];

    configData."rgw".text = "${client.entity}\n";

    idr.ceph-rgw.port = let
      frontends = client.settings.${client.entity}.rgw_frontends or client.settings.client.rgw_frontends or "beast";
      words = lib.filter lib.isString (builtins.split " +" frontends);
      # The ports of `<prefix>port=` and of `<prefix>endpoint=`, whose port
      # is the given one unless it names one.
      portsOf = prefix: implied:
        lib.concatMap (word: let
          plain = builtins.match "${prefix}port=([0-9]+)" word;
          endpoint = builtins.match "${prefix}endpoint=([[][0-9a-fA-F:.]*[]]|[^:]*)(:([0-9]+))?" word;
        in
          if plain != null
          then plain
          else if endpoint != null
          then [
            (
              if lib.elemAt endpoint 2 == null
              then implied
              else lib.elemAt endpoint 2
            )
          ]
          else [])
        words;
      # The first plain port, else the first TLS one, else Ceph's default.
      ports = portsOf "" "80" ++ portsOf "ssl_" "443";
    in
      if ports == []
      then 7480
      else lib.toInt (lib.head ports);

    # The monitors' machines make the declared buckets through the gateway.
    idr.mesh.peers.${client.meshId}.inbound = [
      {
        proto = "tcp";
        inherit (cfg) port;
      }
    ];

    # The gateway starts once the service has its ceph.conf.
    process.argv = [node "await" client.static client.conf (lib.getExe' cfg.package "radosgw") "-f" "--name" client.entity "-c" client.conf "--run-dir" "/run/${runtime}"];

    systemd.service = {
      description = "Ceph RADOS gateway ${client.entity}";
      # The gateway reads its settings when it starts.
      restartTriggers = [client.generation];
      serviceConfig =
        {
          DynamicUser = true;
          RuntimeDirectory = runtime;
          LimitNOFILE = 1048576;
          TasksMax = "infinity";
          AmbientCapabilities = ["CAP_NET_BIND_SERVICE"];
          CapabilityBoundingSet = ["CAP_NET_BIND_SERVICE"];
          RestrictAddressFamilies = ["AF_UNIX" "AF_INET" "AF_INET6" "AF_NETLINK"];
          Restart = "always";
          RestartSec = 5;
          # The wait for the ceph.conf and for the zone, which takes a minute
          # at most and fails then itself.
          TimeoutStartSec = 180;
        }
        // lib.optionalAttrs (site != null) {
          # A gateway that starts before its zone is in the realm's period
          # serves without syncing with the other zones: it waits.
          ExecStartPre = lib.mkAfter ["${zoned} ${client.conf} ${client.entity} ${site.realm} ${site.zone}"];
        };
    };
  };
}
