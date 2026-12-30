# A RADOS gateway: a mesh service of its own that is a client of the cluster.
# Its options are those of its entity's section in the cluster's ceph.conf,
# as `settings."client.rgw.<id>"`.
top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  common = import ./options.nix {inherit lib;};
  inherit (lib) mkOption types;
  cfg = config.idr.ceph-rgw;
  inherit (systemdPackage.stdenv.hostPlatform) system;
  pkgs = top.inputs.nixpkgs.legacyPackages.${system};
  client = config.idr.ceph-client.${cfg.client};
  node = lib.getExe (pkgs.runCommand "idr-ceph-node" {
      nativeBuildInputs = [pkgs.makeWrapper];
      meta.mainProgram = "idr-ceph-node";
    } ''
      makeWrapper ${lib.getExe' (pkgs.callPackage ./programs {}) "idr-ceph-node"} $out/bin/idr-ceph-node --prefix PATH : ${lib.makeBinPath [cfg.package]}
    '');
  # The service manager names the unit after the service's full name.
  unit = baseNameOf (dirOf config.configData."rgw".path);
  # Never a client's directory `idr-ceph-<service>-<client>`.
  runtime = "idr-radosgw-${unit}";
  # The realm and zone that the gateway serves, when its section names them.
  section = client.settings.${client.entity} or {};
  site =
    if section ? rgw_realm && section ? rgw_zone
    then {
      realm = section.rgw_realm;
      zone = section.rgw_zone;
    }
    else null;
  frontend = let
    # Ceph takes an option from the first of these sections that sets it.
    frontends = lib.findFirst (value: value != null) "beast" (map (section: client.settings.${section}.rgw_frontends or null) [client.entity "client" "global"]);
    # Quotes around the value are ceph.conf's own.
    words = lib.filter lib.isString (builtins.split "[ ,\"']+" (common.render frontends));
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
    plain = portsOf "" "80";
    secure = portsOf "ssl_" "443";
  in {
    port = lib.toInt (lib.head (plain ++ secure ++ ["7480"]));
    tls = plain == [] && secure != [];
  };
in {
  _class = "service";
  key = toString ./rgw.nix;
  imports = [
    top.self.modules.service.preset
    (lib.modules.importApply ./client-options.nix top)
    (lib.modules.importApply ./rgw-clients.nix {
      inherit top;
      inherit (frontend) tls;
    })
  ];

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

    idr.ceph-rgw.port = frontend.port;

    idr.mesh.peers.${client.meshId} = {
      dependency = lib.mkDefault true;
      # The monitors' machines make the declared buckets through the gateway.
      inbound.rgw = {
        proto = "tcp";
        inherit (cfg) port;
      };
    };

    # The gateway starts once the cluster serves it.
    idr.ceph-client.${cfg.client}.awaited = true;
    idr.mesh.healthChecks.ready = lib.mkDefault {tcp.port = cfg.port;};
    process.argv =
      [node "await" client.static client.conf client.entity "osds"]
      ++ lib.optionals (site != null) ["zone" site.realm site.zone]
      ++ ["--" (lib.getExe' cfg.package "radosgw") "-f" "--name" client.entity "-c" client.conf "--run-dir" "/run/${runtime}"];

    systemd.service = {
      description = "Ceph RADOS gateway ${client.entity}";
      # The gateway reads its settings when it starts.
      restartTriggers = [client.generation];
      serviceConfig = {
        Type = "exec";
        ExecStartPre = [
          "${node} check-client ${config.configData."ceph-${cfg.client}.json".path}"
          "${pkgs.coreutils}/bin/test -r ${client.static}"
          "${pkgs.coreutils}/bin/test -r ${client.keyring.path}"
          "${pkgs.coreutils}/bin/test -s ${client.keyring.path}"
          "${pkgs.coreutils}/bin/test -x ${lib.getExe' cfg.package "radosgw"}"
        ];
        RuntimeDirectory = runtime;
        LimitNOFILE = 1048576;
        TasksMax = "infinity";
        AmbientCapabilities = ["CAP_NET_BIND_SERVICE"];
        RestrictAddressFamilies = ["AF_UNIX" "AF_INET" "AF_INET6" "AF_NETLINK"];
        Restart = "always";
        RestartSec = 5;
      };
    };
  };
}
