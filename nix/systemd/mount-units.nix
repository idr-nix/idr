{
  inventory,
  byUnit,
  live,
  enabled,
  providers,
  memberships,
  cwd,
  storage,
  exe,
}: {
  config,
  lib,
  pkgs,
  ...
}: let
  socket = "idr-shared-mounts.socket";
  commandKeys = ["ExecCondition" "ExecStartPre" "ExecStart" "ExecStartPost" "ExecReload" "ExecStop" "ExecStopPost"];
  # A provider can outlive every current consumer. Keep the lifetime
  # unit stable when a group moves within that provider's filesystem.
  guard = provider: "idr-shared-mount@${lib.removeSuffix ".service" provider}";
  backing = p: p.spec.providers ++ lib.attrValues p.spec.filesystems;
  guards = lib.zipAttrs (map (p: lib.genAttrs (backing p) (_: p)) (lib.concatLists (lib.attrValues byUnit)));
  guardUnits = lib.mapAttrs' (provider: ps:
    lib.nameValuePair (guard provider) {
      enable = lib.any (p: enabled p.unit) ps;
      description = "Release shared mounts before ${provider} detaches storage";
      after = [provider];
      partOf = [provider];
      restartIfChanged = false;
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = "${pkgs.coreutils}/bin/true";
        ExecStop = lib.unique (map (p: "${exe} release ${p.spec.key}") (lib.filter (p: p.spec.private) ps));
      };
    })
  guards;
  # Generate the command overrides outside the unit's NixOS restart
  # fingerprint. The reconciler handles mount-only changes, even removal.
  dropin = unit: ps: let
    service = config.systemd.services.${unit}.serviceConfig;
    deferred = lib.any (p: p.spec.working) ps;
    dir =
      if deferred
      then cwd unit
      else "-";
    dependencies = [socket] ++ providers ps;
    lifetime = lib.concatStringsSep " " (map (p: "${guard p}.service") (lib.unique (lib.concatMap backing ps)));
    units = lib.concatStringsSep " " dependencies;
    wrap = key: command: let
      match = builtins.match "[[:space:]]*([-+:@!|]*)(.*)" (toString command);
      flags = lib.head match;
      args = lib.last match;
      prefix = lib.replaceStrings ["@"] [""] flags;
    in
      if args == ""
      then "${key}="
      else ''${key}=${prefix}${exe} exec ${
          if key == "ExecStart"
          then "m"
          else if lib.elem key ["ExecStop" "ExecStopPost"]
          then "s"
          else "h"
        }${flags} "${lib.escape ["\\" "\""] dir}" ${args}'';
    commands = key:
      lib.optionalString (service ? ${key}) ''
        ${key}=
        ${lib.concatMapStringsSep "\n" (wrap key) (lib.toList service.${key})}
      '';
  in
    pkgs.writeText "idr-shared-mounts.conf" ''
      [Unit]
      Requires=${units}
      ${lib.optionalString (lifetime != "") "Wants=${lifetime}"}
      After=${units} ${lifetime}
      ${lib.concatMapStringsSep "\n" (p: "RequiresMountsFor=${storage.unitPath p.spec.source}") ps}
      [Service]
      PrivateMounts=yes
      ${lib.optionalString deferred "WorkingDirectory=/"}
      ${lib.concatMapStrings commands commandKeys}
    '';
  overrides = pkgs.linkFarm "idr-shared-mounts" (lib.mapAttrs' (name: ps:
    lib.nameValuePair "${name}.service.d/90-idr-shared-mounts.conf" (dropin name ps))
  live);
  helper = {
    path = [pkgs.acl config.systemd.package];
    unitConfig.StartLimitIntervalSec = 0;
  };
in {
  config = {
    systemd.generators.idr-shared-mounts = lib.mkIf (byUnit != {}) (pkgs.writers.writeNu "idr-shared-mounts-generator" ''
      def main [normal: path, early: path, late: path] {
        ^${pkgs.coreutils}/bin/cp -r ${overrides}/. $early
      }
    '');
    systemd.sockets.idr-shared-mounts = {
      description = "Accept shared mount requests";
      # A socket with a pending stop job refuses to activate the
      # helper for ExecStopPost during shutdown.
      unitConfig.DefaultDependencies = false;
      unitConfig.StopWhenUnneeded = true;
      socketConfig = {
        ListenStream = "/run/idr-shared-mounts.sock";
        SocketMode = "0666";
      };
    };
    systemd.services =
      guardUnits
      # Keep credentials in the native unit so NixOS stops the old
      # invocation before removing its group on a membership change.
      // lib.mapAttrs (_: ps: {
        serviceConfig.SupplementaryGroups = memberships ps;
      }) (lib.filterAttrs (_: ps: memberships ps != []) byUnit)
      // {
        idr-shared-mounts = lib.recursiveUpdate helper {
          description = "Attach service mount trees";
          # A switch would stop the socket and every service requiring it.
          # The apply step retires the outgoing listener instead.
          restartIfChanged = false;
          unitConfig.DefaultDependencies = false;
          after = [socket];
          requires = [socket];
          serviceConfig = {
            ExecStart = "${exe} serve /etc/idr-shared-mounts.json";
            # In-flight mounts outlive the listener that the apply step retires.
            # The unit has to end with the listener: a blocked mount would
            # otherwise keep systemd from activating the next one.
            KillMode = "process";
            UMask = "0022";
          };
        };
        idr-shared-mounts-apply = lib.recursiveUpdate helper {
          description = "Reconcile shared mount trees";
          requiredBy = ["sysinit-reactivation.target"];
          after = ["disko-zfs.service" "systemd-tmpfiles-resetup.service"];
          before = ["sysinit-reactivation.target"];
          unitConfig.ConditionPathExists = lib.mkIf (byUnit == {}) "/run/idr-shared-mounts/active.json";
          serviceConfig = {
            Type = "oneshot";
            ExecStart = "${exe} apply ${inventory}";
            UMask = "0022";
          };
        };
      };
    environment.etc."idr-shared-mounts.json".source = inventory;
    system.preSwitchChecks.idr-shared-mounts = ''
      if [ "$2" != boot ] && [ -f /run/idr-shared-mounts/active.json ]; then
        ${exe} check ${inventory}
      fi
    '';
  };
}
