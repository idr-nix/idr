top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkDefault mkIf mkOption types;
  cfg = config.idr.mariadb;
  inherit (cfg) galera;
  mesh = config.idr.mesh;
  unit = config.systemd.unitName;
  pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
  founder = "galera-founder";
  controls = [
    "wsrep_on"
    "wsrep_new_cluster"
    "wsrep_cluster_address"
    "wsrep_node_name"
    "wsrep_node_address"
    "wsrep_node_incoming_address"
    "wsrep_sst_receive_address"
    "wsrep_start_position"
  ];
  # MariaDB treats dashes and underscores in option names alike.
  normalize = key: lib.removePrefix "loose_" (lib.replaceStrings ["-"] ["_"] (lib.toLower key));
  settingsNamed = names:
    lib.concatMap (group:
      lib.attrsToList (lib.filterAttrs (key: value: value != null && lib.elem (normalize key) names) group))
    (lib.attrValues cfg.settings);
  conflicts = map (setting: setting.name) (settingsNamed controls);
  sstSecrets = lib.optionals galera.enable (
    lib.filter top.idr-lib.isSecret (map (setting: setting.value) (settingsNamed ["wsrep_sst_auth"]))
  );
  parameters = pkgs.writeText "mariadb-galera.json" (builtins.toJSON {
    inherit (cfg) port socket user;
    inherit (galera) ports;
    inherit (mesh) id;
    data = cfg.dataDir;
    config = "${builtins.dirOf cfg.socket}/my.cnf";
    directory = mesh.sharedDirectory;
    file = "${founder}.json";
    server = lib.getExe' cfg.package "mariadbd";
    client = lib.getExe' cfg.package "mariadb";
    defaults = lib.getExe' cfg.package "my_print_defaults";
    ip = lib.getExe' pkgs.iproute2 "ip";
    install = lib.getExe' pkgs.coreutils "install";
    sync = lib.getExe' pkgs.coreutils "sync";
    setpriv = lib.getExe' pkgs.util-linux "setpriv";
  });
  helper = toString (pkgs.writers.writeNu "mariadb-galera" (
    builtins.readFile ../mesh/own-address.nu + builtins.readFile ./galera/galera.nu
  ));
  port = default: description:
    mkOption {
      type = types.ints.between 1 65535;
      inherit default description;
    };
  tcp = port: {
    inherit port;
    proto = "tcp";
  };
in {
  _class = "service";
  key = toString ./galera.nix;
  imports = [
    (top.idr-lib.blockSecretRotation "The members of MariaDB ${unit} still use the previous wsrep_sst_auth for state transfers. Create another SQL account and set wsrep_sst_auth to a new secret for it instead of replacing this one."
      sstSecrets)
  ];

  options.idr.mariadb.galera = {
    enable = lib.mkEnableOption "a Galera cluster of this service's instances on the mesh";
    psk = mkOption {
      type = top.idr-lib.types.secret;
      description = "WireGuard preshared key shared by the cluster members.";
    };
    ports = {
      group = port 4567 "TCP port for group communication and replication, the same on each member.";
      ist = port 4568 "TCP port on which a returning member receives the transactions it missed, the same on each member.";
      sst = port 4444 "TCP port on which a member receives a full copy of the data, the same on each member.";
    };
  };

  config = lib.mkMerge [
    (mkIf galera.enable {
      assertions = [
        {
          assertion = mesh.enable && mesh.instanceName != null;
          message = "idr.mariadb.galera of ${unit} requires a named mesh instance.";
        }
        {
          assertion = lib.allUnique ([cfg.port] ++ lib.attrValues galera.ports);
          message = "MariaDB ${unit} needs distinct SQL, group, IST and SST ports.";
        }
        {
          assertion = conflicts == [];
          message = "idr.mariadb.settings of ${unit} sets options that idr.mariadb.galera manages: ${lib.concatStringsSep ", " conflicts}.";
        }
      ];
    })
    (mkIf (galera.enable && mesh.enable) {
      idr.mariadb = {
        startup.command = [helper "plan" "${parameters}"];
        settings.mysqld = {
          wsrep_provider = mkDefault "${pkgs.mariadb-galera}/lib/galera/libgalera_smm.so";
          wsrep_cluster_name = mkDefault mesh.id;
          wsrep_sst_method = mkDefault "rsync";
          binlog_format = mkDefault "ROW";
          default_storage_engine = mkDefault "InnoDB";
          innodb_autoinc_lock_mode = mkDefault 2;
        };
      };
      idr.network.restartOnAddressChange = mkDefault true;
      idr.mesh = {
        instanceName = mkDefault {generate = true;};
        shared = [founder];
        peers.${mesh.id} = {
          inherit (galera) psk;
          inbound = {
            galera-group = tcp galera.ports.group;
            galera-ist = tcp galera.ports.ist;
            galera-sst = tcp galera.ports.sst;
          };
        };
        healthChecks.galera.exec = [helper "ready" "${parameters}"];
        rolling = {
          enable = mkDefault true;
          maxConcurrency = mkDefault 1;
          restartCheck = mkDefault [helper "restart" "${parameters}"];
        };
      };
      systemd.service = {
        # The SST scripts of the server find their tools here.
        path = [
          cfg.package
          pkgs.bash
          pkgs.coreutils
          pkgs.findutils
          pkgs.gawk
          pkgs.gnugrep
          pkgs.gnused
          pkgs.gnutar
          pkgs.gzip
          pkgs.inetutils
          pkgs.iproute2
          pkgs.netcat
          pkgs.procps
          pkgs.pv
          pkgs.rsync
          pkgs.socat
          pkgs.stunnel
          pkgs.util-linux
          pkgs.which
        ];
        serviceConfig = {
          ExecStartPre = [
            "${helper} reserve ${parameters}"
            "+${helper} propose ${parameters}"
          ];
          AmbientCapabilities = lib.optional (lib.any (port: port < 1024) (lib.attrValues galera.ports)) "CAP_NET_BIND_SERVICE";
          # The startup command reads the member's own address over netlink.
          RestrictAddressFamilies = ["AF_UNIX" "AF_INET" "AF_INET6" "AF_NETLINK"];
        };
      };
    })
  ];
}
