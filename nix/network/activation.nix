{
  checked,
  rootNeeds,
  rootFiltered,
  pkg,
  entries,
  connected,
  hardening,
}: {
  config,
  lib,
  options,
  pkgs,
  ...
}: let
  cfg = config.idr.network;
  command = lib.getExe pkg;
  deadline = toString cfg.activationTimeoutSeconds;
  physical = lib.optionals cfg.physical.enable ["idr-physical-netns.service" "idr-physical-firewall.service"];
  forwarding = v6: modern:
    if !v6
    then ["net.ipv4.ip_forward"]
    else if modern
    then ["net.ipv6.conf.all.force_forwarding" "net.ipv6.conf.default.force_forwarding"]
    else ["net.ipv6.conf.all.forwarding"];
  setting = key: config.boot.kernel.sysctl.${key} or null;
  sysctl = "${pkgs.procps}/bin/sysctl";
  forward = v6: {name, ...}: let
    unit = name;
    needed = rootNeeds v6;
    managed = modern: lib.filter (key: setting key == null) (forwarding v6 modern);
    saved = "/run/${unit}/previous.conf";
  in
    if !rootFiltered || (managed true == [] && managed false == [])
    then {enable = false;}
    else {
      description = "Forward traffic through the root namespace";
      wantedBy = lib.optionals needed ["multi-user.target" "nftables.service"];
      requires = ["nftables.service"];
      after = ["systemd-sysctl.service" "nftables.service"];
      before = ["idr-networkd.service" "idr-network-commit.service"];
      requiredBy = lib.optional needed "idr-network-commit.service";
      # Stopping it ends forwarding, also for a deployment's whole duration.
      stopIfChanged = false;
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        RuntimeDirectory = unit;
        ExecStart = pkgs.writers.writeNu "enable-forwarding" ''
          # A live switch can install the next kernel before it boots.
          let keys = if ("/proc/sys/net/ipv6/conf/all/force_forwarding" | path exists) {
            ${builtins.toJSON (managed true)}
          } else {
            ${builtins.toJSON (managed false)}
          }
          if ($keys | is-empty) {
            touch ${saved}
          } else {
            ^${sysctl} ...$keys | save --force --raw ${saved}
            ^${sysctl} -qw ...($keys | each {|key| $"($key)=1"})
          }
        '';
        ExecStopPost = "${sysctl} -qp ${saved}";
      };
    };

  request = action:
    hardening.local {
      Type = "oneshot";
      DynamicUser = false;
      ReadWritePaths = ["/run/idr-network"];
      ExecStart = "${command} ${action} ${deadline}";
      TimeoutStartSec = cfg.activationTimeoutSeconds + 5;
    };
in {
  options.idr.network.publishedUnits = lib.mkOption {
    type = lib.types.listOf lib.types.str;
    internal = true;
    readOnly = true;
    default = lib.attrNames (lib.filterAttrs (_: entry:
      lib.any (link: link.publish != []) (lib.attrValues (connected.${entry.net.namespace} or {})))
    entries);
    description = "Units sharing a network namespace that receives published traffic.";
  };
  options.idr.network.awaitedUnits = lib.mkOption {
    type = lib.types.listOf lib.types.str;
    internal = true;
    readOnly = true;
    default = lib.filter (key: !lib.hasSuffix "@" key) (lib.attrNames entries);
    description = "Units with a declared network whose start precedes the confirmation of the network.";
  };
  config = lib.mkMerge [
    (lib.mkIf cfg.enable {
      assertions = [
        {
          assertion = lib.all (v6: !rootNeeds v6 || lib.all (key: lib.elem (setting key) [null true 1 "1"]) (forwarding v6 (lib.versionAtLeast config.boot.kernelPackages.kernel.version "6.17"))) [false true];
          message = "Routes and publications through root conflict with disabled IP forwarding in boot.kernel.sysctl.";
        }
      ];
      boot.kernelModules = ["dummy" "veth" "nf_tables" "nf_conntrack"];
      system.preSwitchChecks.idr-network = ''
        if [ "$2" != boot ]; then
          ${command} preflight ${checked}
        fi
      '';
      systemd.services = {
        # Keep the unit installed while forwarding is safe. The daemon
        # stops it after the last root publication drains.
        idr-network-forwarding = forward false;
        idr-network-forwarding6 = forward true;
        # Only removal of the unit releases the old root-link names.
        # An ordinary daemon stop or upgrade must leave workloads online.
        idr-network-hosts = {
          description = "Hold IDR network resources in the host namespaces";
          wantedBy = ["multi-user.target"];
          before = ["idr-networkd.service"];
          after = physical;
          restartIfChanged = false;
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
            ExecStart = "${pkgs.coreutils}/bin/true";
            ExecStop = "${command} release-hosts";
          };
        };
        idr-networkd = {
          description = "Reconcile network namespaces and links";
          wantedBy = ["multi-user.target"];
          after = physical ++ ["systemd-tmpfiles-setup.service"];
          requires = physical;
          wants = ["idr-network-hosts.service"];
          stopIfChanged = false;
          unitConfig.StartLimitIntervalSec = 0;
          serviceConfig = hardening.namespaceManager {
            Type = "notify";
            ImportCredential = ["idr.workspace-id"];
            ExecStart = "${command} run";
            Restart = "always";
            RestartSec = 1;
            RuntimeDirectory = "idr-network";
            RuntimeDirectoryPreserve = true;
            # Namespace pins must be mounts in the host's mount namespace.
            # ip netns pids needs ptrace permission to see the network
            # namespaces of services that run under other UIDs.
            CapabilityBoundingSet = ["CAP_SYS_ADMIN" "CAP_NET_ADMIN" "CAP_NET_RAW" "CAP_DAC_OVERRIDE" "CAP_DAC_READ_SEARCH" "CAP_SYS_PTRACE"];
          };
        };
        # Only prerequisites run here. Waiting for applications before
        # switch-to-configuration has started them would deadlock the switch.
        idr-network-prepare = {
          description = "Prepare declared network namespaces";
          wantedBy = ["multi-user.target"];
          requiredBy = ["sysinit-reactivation.target"];
          before = ["sysinit-reactivation.target"];
          partOf = ["sysinit-reactivation.target"];
          wants = ["idr-networkd.service"];
          after = ["idr-networkd.service"];
          serviceConfig = request "prepare" // {RemainAfterExit = true;};
        };
        idr-network-commit = {
          description = "Switch network publications and confirm convergence";
          wantedBy = ["multi-user.target"];
          wants = ["idr-network-prepare.service"];
          after = ["idr-network-prepare.service"] ++ map (unit: "${unit}.service") cfg.awaitedUnits;
          restartTriggers = [checked];
          # The switch starts this unit with new units, after its restart
          # phase. A failed activation can run it again on rollback.
          serviceConfig = request "commit";
        };
      };
    })
    (lib.optionalAttrs (options ? idr.telemetry) (lib.mkIf cfg.enable {
      idr.telemetry.sources.network.units = ["idr-networkd.service" "idr-network-prepare.service" "idr-network-commit.service" "idr-network-forwarding.service" "idr-network-forwarding6.service"];
    }))
    (lib.mkIf (!cfg.enable) {
      systemd.services.idr-network-retire = {
        description = "Release IDR network resources";
        requiredBy = ["sysinit-reactivation.target"];
        before = ["sysinit-reactivation.target"];
        after = ["idr-networkd.service"];
        conflicts = ["idr-networkd.service"];
        unitConfig.ConditionPathExists = "/run/idr-network/root";
        serviceConfig = {
          Type = "oneshot";
          ExecStart = "${command} retire";
          TimeoutStartSec = cfg.activationTimeoutSeconds;
        };
      };
    })
  ];
}
