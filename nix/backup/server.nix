_: {
  config,
  lib,
  options,
  pkgs,
  ...
}: let
  cfg = config.idr.backup.server;
  identity = (builtins.head (builtins.filter (key: key.type == "ed25519") config.services.openssh.hostKeys)).path;
  machineId = config.idr.preset.base.id or null;
  localMachine =
    if machineId == null
    then null
    else "${config.networking.hostName}-${machineId}";
  targets = lib.listToAttrs (lib.concatMap (node: let
    profile = node.profiles.system or {};
    idr = profile.path.idr or {};
    meta = idr.meta or {};
    name = "${meta.machine}-${meta.machineId}";
  in
    lib.optional ((meta.backup or null) != null && (meta.sshHostPublicKey or null) != null && (idr.qemuProcess or null) == null && name != localMachine)
    (lib.nameValuePair name {
      inherit (meta) machineId;
      inherit (meta.backup) user datasets port networkPrefix;
      alias = "idr-backup-${name}";
      host = node.hostname;
      destination = "${cfg.dataset}/${name}";
      sshOptions = (profile.sshOpts or []) ++ (node.sshOpts or []) ++ idr.globalSshOpts;
      knownHosts = pkgs.writeText "idr-backup-${name}.known-hosts" ''
        * ${meta.sshHostPublicKey}
      '';
    }))
  cfg.nodes);
  workspaceRoute = target: let
    machine = lib.concatStringsSep ":" (lib.genList (i: builtins.substring (4 * i) 4 target.machineId) 3);
  in {
    workspace = true;
    proto = "tcp";
    inherit (target) port;
    masquerade = true;
    destinations = ["${target.networkPrefix}:0:0:${machine}"];
  };
  prepare = pkgs.writers.writeNu "idr-backup-prepare" ''
    let dataset = ${builtins.toJSON cfg.dataset}
    let exists = ^/run/booted-system/sw/bin/zfs list -H -o name $dataset | complete
    if $exists.exit_code != 0 {
      ^/run/booted-system/sw/bin/zfs create -p -o canmount=off -o mountpoint=none $dataset
    }
    ^/run/booted-system/sw/bin/zfs set syncoid:sync=false $dataset
  '';
  worker = pkgs.writers.writeNu "idr-backup" (builtins.readFile ./replicate.nu);
in {
  options.idr.backup.server = {
    enable = lib.mkEnableOption "pull backups for deployed IDR machines";
    nodes = lib.mkOption {
      type = lib.types.listOf lib.types.raw;
      default = [];
      description = "Deploy-rs nodes whose production system profiles this server backs up.";
    };
    dataset = lib.mkOption {
      type = lib.types.str;
      example = "p1/backups";
      description = "Destination dataset under an imported ZFS pool. Created if absent.";
    };
    interval = lib.mkOption {
      type = lib.types.str;
      default = "*:0/5";
      description = "Systemd calendar interval for replication.";
    };
  };

  config = lib.mkIf cfg.enable (lib.mkMerge [
    {
      idr.network.namespaces.backup.links.physical = {
        ssh =
          lib.mapAttrsToList (_: target: {
            inherit (target) host port;
            sshOpts = target.sshOptions;
          })
          targets;
        routes = lib.mapAttrs (_: workspaceRoute) (lib.filterAttrs (_: t: t.networkPrefix != null) targets);
      };
      # Without a physical namespace, the jobs' routes pass through root.
      networking = lib.mkIf (!config.idr.network.physical.enable) {
        nftables.enable = lib.mkDefault true;
        firewall.filterForward = lib.mkDefault true;
      };
      # Target names depend on deploy metadata. Keep them out of the
      # modular service inventory used to evaluate that metadata.
      system.services.idr-backup = {
        idr.network = {
          join = "backup";
          units = lib.attrNames targets;
          # Preparation and ZFS receive need administrative filesystem operations.
          keepCapabilities.service = ["CAP_SYS_ADMIN"];
          keepCapabilities.services = lib.mapAttrs (_: _: ["CAP_SYS_ADMIN"]) targets;
        };
        process.argv = [prepare];
        systemd.service = {
          description = "Prepare the backup destination";
          aliases = ["idr-backup-prepare.service"];
          wantedBy = ["multi-user.target" "sysinit-reactivation.target"];
          after = ["zfs.target"];
          before = ["sanoid.service"];
          partOf = ["sysinit-reactivation.target"];
          serviceConfig = {
            Type = "oneshot";
            Restart = "no";
            RemainAfterExit = true;
          };
        };
        systemd.services =
          lib.mapAttrs (name: target: {
            description = "Back up ${name}";
            startAt = cfg.interval;
            after = ["idr-backup.service" "network.target" "sshd.service"];
            requires = ["idr-backup.service"];
            path = [pkgs.openssh pkgs.sanoid pkgs.coreutils];
            serviceConfig = {
              Type = "oneshot";
              ExecStart = "${worker} ${pkgs.writers.writeJSON "${target.alias}.json" (target // {inherit identity;})}";
              User = "root";
              RuntimeDirectory = target.alias;
              RuntimeDirectoryMode = "0700";
              UMask = "0077";
              PrivateTmp = true;
              ImportCredential = ["idr.workspace-id"];
            };
          })
          targets;
      };

      services.sanoid.datasets.${cfg.dataset} = {
        use_template = ["idr_long_term"];
        recursive = true;
        autosnap = false;
        autoprune = true;
      };
    }
    (lib.optionalAttrs (options ? idr.telemetry) {
      idr.telemetry.helperUnits.idr-backup =
        lib.mapAttrsToList (_: target: "${target.alias}.timer") targets;
    })
  ]);
}
