top: {
  config,
  lib,
  options,
  pkgs,
  ...
}: let
  cfg = config.idr.disk-unlock.server;
  hasSources = cfg.sources != [];
  members = lib.filterAttrs (_: member: builtins.elem "unlock-server" (member.groups or [])) top.idr-lib.team;
  member = members.${cfg.member};
  port = member.port or 64998;
  # A socket that changes its binding needs a new unit on a live switch.
  listener = "idr-disk-unlock-${toString port}";
  worker = "${listener}@";
  sshPrivateKey = (builtins.head (builtins.filter (key: key.type == "ed25519") config.services.openssh.hostKeys)).path;
  targets = lib.listToAttrs (lib.concatMap (node: let
    profile = node.profiles.system or {};
    idr = profile.path.idr or {};
    meta = idr.meta or {};
    diskKey = meta.disko.preFormatFiles."/disk-key.txt" or null;
  in
    lib.optional ((diskKey.key or null) != null && (meta.initrdHostPublicKey or null) != null && (idr.qemuProcess or null) == null)
    (lib.nameValuePair "${meta.machine}-${meta.machineId}" {
      inherit diskKey;
      host = node.hostname;
      port = meta.initrdPort;
      hostPublicKey = meta.initrdHostPublicKey;
      sshOpts = (profile.sshOpts or []) ++ (node.sshOpts or []) ++ idr.globalSshOpts;
    }))
  cfg.nodes);
  manifest = pkgs.writers.writeJSON "idr-disk-unlock.json" {
    inherit sshPrivateKey;
    targets =
      lib.mapAttrs (name: target: {
        inherit (target) host port sshOpts;
        diskKey = config.sops.secrets."idr-disk-unlock-${name}".path;
        knownHosts = pkgs.writeText "idr-disk-unlock-${name}.known-hosts" ''
          * ${target.hostPublicKey}
        '';
      })
      targets;
  };
  unlock = pkgs.writers.writeNu "idr-disk-unlock" (builtins.readFile ./unlock.nu);
in {
  options.idr.disk-unlock.server = {
    enable = lib.mkEnableOption "automatic disk unlocking for deployed machines";
    sources = lib.mkOption {
      type = lib.types.listOf lib.types.nonEmptyStr;
      default = [];
      example = ["192.0.2.0/24" "2001:db8:1::/64"];
      description = "One or more client IP addresses or networks allowed to send unlock notifications.";
    };
    nodes = lib.mkOption {
      type = lib.types.listOf lib.types.raw;
      default = [];
      description = "Deploy-rs nodes whose production system profiles this server may unlock.";
    };
    member = lib.mkOption {
      type = lib.types.str;
      default = "${config.networking.hostName}-${config.idr.preset.base.id}";
      defaultText = lib.literalExpression ''"''${config.networking.hostName}-''${config.idr.preset.base.id}"'';
      description = "Team system member in the unlock-server group, providing this server's notification port.";
    };
    timeout = lib.mkOption {
      type = lib.types.ints.positive;
      default = 120;
      description = "Maximum time in seconds to handle a notification and unlock its target.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = hasSources;
        message = "Set idr.disk-unlock.server.sources to at least one client address or network.";
      }
    ];

    # Without a physical namespace, the port and the routes pass through root.
    networking = lib.mkIf (!config.idr.network.physical.enable) {
      nftables.enable = lib.mkDefault true;
      firewall.filterForward = lib.mkDefault true;
    };
    idr =
      {
        network.namespaces.disk-unlock.links.physical = {
          # Report missing sources at the server option before validating the publication.
          publish.notify = lib.mkIf hasSources {
            proto = "tcp";
            inherit port;
            inherit (cfg) sources;
          };
          ssh =
            lib.mapAttrsToList (_: target: {
              inherit (target) host port;
              sshOpts = ["-p" (toString target.port)] ++ target.sshOpts;
            })
            targets;
        };
      }
      // lib.optionalAttrs (options ? idr.telemetry) {
        telemetry.helperUnits.${worker} = ["${listener}.socket"];
      };

    sops.secrets = lib.mapAttrs' (name: target:
      lib.nameValuePair "idr-disk-unlock-${name}" {
        inherit (target.diskKey) sopsFile key;
        format = "json";
        mode = "0400";
      })
    targets;

    systemd.sockets.${listener} = {
      description = "Disk-unlock notifications";
      wantedBy = ["multi-user.target"];
      aliases = ["idr-disk-unlock.socket"];
      listenStreams = [(toString port)];
      unitConfig.DefaultDependencies = false;
      conflicts = ["shutdown.target"];
      before = ["shutdown.target"];
      wants = [config.idr.network.prepareUnit];
      after = [config.idr.network.prepareUnit];
      socketConfig = {
        Accept = true;
        inherit (config.systemd.services.${worker}.serviceConfig) NetworkNamespacePath;
      };
    };

    system.services.${worker} = {
      idr.network.join = "disk-unlock";
      process.argv = [unlock manifest];
      systemd.service = {
        description = "Unlock a configured machine";
        wantedBy = [];
        # A request during activation must not start the old secrets unit
        # between its stop and the systemd daemon reload. The initrd retries.
        requisite = lib.optional config.sops.useSystemdActivation "sops-install-secrets.service";
        after = lib.optional config.sops.useSystemdActivation "sops-install-secrets.service";
        path = [pkgs.openssh pkgs.coreutils];
        serviceConfig = {
          Type = "oneshot";
          Restart = "no";
          StandardInput = "socket";
          StandardOutput = "journal";
          StandardError = "journal";
          TimeoutStartSec = cfg.timeout;
        };
      };
    };
  };
}
