# The declarations of mesh services, idr.mesh.declarations. As root and on the
# host, idr-mesh-declaration records when this machine's instance first saw
# each declaration: at boot and after each deployment that changes one or its
# secrets. It gives the workload the declaration, with the digest of the
# secrets, which the workload's units cannot always read. While the workload
# runs, it proposes the declaration as the service's shared value when it is
# newer than the stored one, once the mesh has read the stored value from etcd
# for the running namespace: also when the workload starts, when the value is
# marked fresh, and when it changes, as when it was lost. The workload's units
# ask with the declaration's `check` whether the service follows theirs.
{
  hardening,
  meshServices,
  identity,
  shared,
  value,
  given,
}: {
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.idr.mesh;
  systemctl = lib.getExe' config.systemd.package "systemctl";
  exe = lib.getExe (pkgs.callPackage ./declaration {});
  declaring = lib.filterAttrs (_: service: service.declarations != {}) meshServices;
  records = "/var/lib/idr-mesh-declarations";
  # A declaration can read a secret kept by another user on the machine.
  # Keep those paths visible but limit writes to the instance's records.
  recorder = hardening.local {
    Type = "oneshot";
    DynamicUser = false;
    CapabilityBoundingSet = ["CAP_DAC_READ_SEARCH"];
    ProtectHome = "read-only";
    PrivateTmp = false;
    PrivateDevices = false;
    TemporaryFileSystem = [];
    ReadWritePaths = ["${records}/%i" (given "%i")];
  };
  secretTargets = service: lib.unique (lib.concatMap (declared: map (secret: secret.restartTarget) declared.secrets) (lib.attrValues service.declarations));
  settings = name: service:
    pkgs.writeText "idr-mesh-declarations-${name}.json" (builtins.toJSON {
      unit = name;
      inherit systemctl;
      drafts = "/var/lib/idr-mesh/drafts";
      declarations =
        lib.mapAttrsToList (declaration: declared: {
          name = declaration;
          file = "${declared.file}";
          secrets = map (secret: toString secret.path) declared.secrets;
          inherit (declared) share;
          record = "${records}/${name}/${identity service}/${declaration}.json";
          own = "${given name}/${declaration}.json";
          current = value name service declaration;
          proposal = "${shared name service}/proposals/${declaration}.json";
        })
        service.declarations;
    });
in {
  config = lib.mkIf (cfg.enable && declaring != {}) {
    systemd.tmpfiles.rules =
      [
        "d ${records} 0700 root root -"
        "d /run/idr-mesh-declarations 0710 root idr-mesh -"
      ]
      ++ lib.concatMap (name: [
        "d ${records}/${name} 0700 root root -"
        "d ${given name} 0755 root root -"
      ]) (lib.attrNames declaring);
    environment.etc = lib.mapAttrs' (name: service: lib.nameValuePair "idr-mesh/declarations/${name}.json" {source = settings name service;}) declaring;
    # A changed secret is a new declaration.
    idr.secrets-restarts = lib.concatLists (lib.mapAttrsToList (name: service:
      map (target: {
        service = "idr-mesh-declared@${name}";
        inherit target;
      }) (secretTargets service))
    declaring);
    systemd.services =
      lib.concatMapAttrs (name: service:
        {
          "idr-mesh-declared@${name}" = {
            description = "Apply the declarations of ${name}";
            wantedBy = ["multi-user.target"];
            wants = secretTargets service;
            after = secretTargets service;
            restartTriggers = [(settings name service)];
            serviceConfig =
              recorder
              // {
                RemainAfterExit = true;
                ExecStart = [
                  "${exe} record /etc/idr-mesh/declarations/${name}.json"
                  # A start would join a run that has read the previous settings.
                  "${systemctl} --no-block restart idr-mesh-declare@${name}.service"
                ];
              };
          };
        }
        # The workload's units start once the machine has recorded its
        # declaration, in the directory that they see.
        // lib.genAttrs ([name] ++ map (unit: "${name}-${unit}") service.units) (unit:
          {
            wants = ["idr-mesh-declared@${name}.service"];
            after = ["idr-mesh-declared@${name}.service"];
            serviceConfig = {
              BindReadOnlyPaths = ["${given name}:/run/idr-mesh/declarations"];
              # The start that the workload wants joins a run that goes on
              # already, which may have found the workload stopped and proposes
              # nothing. A restart runs once the workload has started.
              ExecStartPost = lib.mkIf (unit == name) (lib.mkAfter ["-+${systemctl} --no-block restart idr-mesh-declare@${name}.service"]);
            };
          }
          // lib.optionalAttrs (unit == name) {wants = ["idr-mesh-declared@${name}.service" "idr-mesh-declare@${name}.service"];}))
      declaring
      // {
        # A stored value that changes while idr-mesh-declare@ runs can be one
        # that it has already read. This waits for that run, and has another.
        "idr-mesh-declare-again@" = {
          description = "Look at the changed stored declarations of %i";
          after = ["idr-mesh-declare@%i.service"];
          unitConfig.StartLimitIntervalSec = 0;
          serviceConfig = hardening.local {
            Type = "oneshot";
            DynamicUser = false;
            ExecStart = "${systemctl} --no-block start idr-mesh-declare@%i.service";
          };
        };
        # No RemainAfterExit: each start of the workload and each change of a
        # stored value runs it again.
        "idr-mesh-declare@" = {
          description = "Propose the declarations of %i";
          wants = ["idr-mesh-netd.socket"];
          after = ["idr-mesh-netd.socket" "%i.service"];
          unitConfig.StartLimitIntervalSec = 0;
          serviceConfig =
            recorder
            // {
              # The proposal is renamed from drafts on the same mount.
              ReadWritePaths = recorder.ReadWritePaths ++ ["/var/lib/idr-mesh"];
              ExecStartPre = "/etc/idr-mesh/bin/idr-mesh ctl ensure %i";
              ExecStart = "${exe} note /etc/idr-mesh/declarations/%i.json";
              # A restart ends a run that goes on, which is no failure: a
              # deployment that ends before the next run would report it.
              SuccessExitStatus = "SIGTERM";
              # While etcd does not take a proposal.
              Restart = "on-failure";
              RestartSec = "30s";
              TimeoutStartSec = "5min";
            };
        };
      };
    systemd.paths = lib.mapAttrs' (name: service:
      lib.nameValuePair "idr-mesh-declare@${name}" {
        description = "Stored declarations of ${name}";
        wantedBy = ["paths.target"];
        pathConfig = {
          Unit = "idr-mesh-declare-again@${name}.service";
          # And once the values are marked fresh for the running namespace.
          PathChanged = map (value name service) (lib.attrNames service.declarations) ++ ["${shared name service}/values/.fresh.json"];
        };
      })
    declaring;
  };
}
