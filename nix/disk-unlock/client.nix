top: {
  config,
  lib,
  pkgs,
  utils,
  ...
}: let
  cfg = config.idr.disk-unlock.client;
  servers = lib.filterAttrs (name: member:
    name
    != config.idr.disk-unlock.server.member
    && builtins.elem "unlock-server" (member.groups or []))
  top.idr-lib.team;
  requestName = "${config.networking.hostName}-${config.idr.preset.base.id}";
  nc = "${pkgs.netcat}/bin/nc";
  initrdUnit = {
    before = ["initrd-switch-root.target"];
    conflicts = ["initrd-switch-root.target"];
    unitConfig = {
      DefaultDependencies = false;
      ConditionCredential = "!idr.workspace-id";
    };
  };
  perServer = makeUnit:
    lib.mapAttrs' (name: member:
      lib.nameValuePair "idr-request-disk-unlock-${name}" (lib.mkMerge [initrdUnit (makeUnit name member)]))
    servers;
  prompt = "/run/systemd/ask-password/ask.*";
  # RTMGRP_LINK and the address and route groups for each possible family.
  # IPv6 link-local configuration often finishes after an IPv4 callback.
  networkGroups = host: let
    ipv4 = 16 + 64;
    ipv6 = 256 + 1024;
  in
    1
    + (
      if top.idr-lib.isIPv4 host
      then ipv4
      else if top.idr-lib.isIPv6 host
      then ipv6
      else ipv4 + ipv6
    );
in {
  options.idr.disk-unlock.client = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default =
        (config.idr.preset.base.enable or false)
        && !config.boot.isContainer
        && (config.idr.preset.base.preFormatFiles."/disk-key.txt".key or null) != null
        && servers != {};
      defaultText = "Enabled for encrypted IDR machines when the team has other unlock servers.";
      description = "Whether to request disk unlocking from the team's unlock servers during initrd.";
    };
    interval = lib.mkOption {
      type = lib.types.ints.positive;
      default = 30;
      description = "Seconds to wait after a request before retrying if the network does not change.";
    };
  };

  config = lib.mkIf cfg.enable {
    boot.initrd = {
      network = {
        enable = true;
        ssh = {
          enable = true;
          authorizedKeys =
            config.users.users.root.openssh.authorizedKeys.keys
            ++ map (member: "restrict ${member.sshPublicKey}") (lib.attrValues servers);
        };
      };
      systemd = {
        users.root.shell = "/bin/systemd-tty-ask-password-agent";
        storePaths = [nc];
        # The SSH password agent returns successfully even when no question is pending.
        paths = perServer (name: _: {
          description = "Wait for a disk password request before notifying ${name}";
          wantedBy = ["initrd.target"];
          pathConfig = {
            PathExistsGlob = prompt;
            Unit = "%p.timer";
          };
        });
        services = perServer (name: member: {
          description = "Request disk unlocking from ${name}";
          after = ["sshd.service"];
          unitConfig.ConditionPathExistsGlob = prompt;
          # The delay limits the rate. Hitting systemd's start limit would stop retries.
          startLimitIntervalSec = 0;
          serviceConfig = {
            Type = "oneshot";
            StandardInputText = requestName;
            ExecStart = [
              "${pkgs.coreutils}/bin/sleep 1"
              (utils.escapeSystemdExecArgs ["${pkgs.coreutils}/bin/timeout" "--verbose" "10" nc "-vN" "-w" "5" "--" member.hostname (member.port or 64998)])
            ];
            # nc's -w does not cover DNS. Both connection errors and the overall
            # timeout are retryable. Switch-root cancels requests with SIGTERM.
            SuccessExitStatus = "1 124 SIGTERM";
          };
        });
        sockets = perServer (name: member: {
          description = "Retry disk-unlock requests to ${name} on network changes";
          socketConfig = {
            ListenNetlink = "route ${toString (networkGroups member.hostname)}";
            # nc does not read netlink. Discard the burst after the attempt.
            FlushPending = true;
          };
        });
        timers = perServer (name: _: {
          description = "Retry disk-unlock requests to ${name}";
          wants = ["%p.socket"];
          timerConfig = {
            OnActiveSec = 0;
            OnUnitInactiveSec = "${toString cfg.interval}s";
            AccuracySec = "1s";
          };
        });
      };
    };
  };
}
