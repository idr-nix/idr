{
  setupExe,
  meshServices,
  meshEtcd,
}: {
  config,
  lib,
  pkgs,
  ...
}: let
  physical = import ../preset/network/units.nix {inherit config lib;};
  hardening = import ../systemd/hardening.nix lib;
  enabled = lib.filterAttrs (_: service: service.rolling.enable) meshServices;
  deferred = lib.filterAttrs (_: service: !service.rolling.wait) enabled;
  # These directives are ignored or handled as reloads by the NixOS service
  # unit comparison. Their changes must never trigger an asynchronous restart.
  ignored = [
    "Description"
    "Documentation"
    "OnFailure"
    "OnSuccess"
    "OnFailureJobMode"
    "IgnoreOnIsolate"
    "StopWhenUnneeded"
    "RefuseManualStart"
    "RefuseManualStop"
    "AllowIsolate"
    "CollectMode"
    "SourcePath"
    "X-Reload-Triggers"
    "ExecReload"
  ];
  # NixOS leaves [Install] out of the comparison too.
  outsideInstall = lines:
    (lib.foldl' (seen: line: let
        header = builtins.match "[[](.*)[]]" line;
        section =
          if header == null
          then seen.section
          else lib.head header;
      in {
        inherit section;
        kept = seen.kept ++ lib.optional (section != "Install" && line != "") line;
      }) {
        section = "";
        kept = [];
      }
      lines)
    .kept;
  generation = name:
    builtins.hashString "sha256" (lib.concatStringsSep "\n" (lib.filter
      (line: !(lib.any (directive: lib.hasPrefix "${directive}=" line) ignored))
      (outsideInstall (lib.splitString "\n" config.systemd.units."${name}.service".text))));
  # The digest as a file of its own, which a drop-in, outside the unit text
  # that it digests, gives each invocation as its credential.
  digests = lib.mapAttrs (name: _: pkgs.writeText "idr-mesh-roll-${name}-generation" (generation name)) enabled;
  configFor = name: service:
    pkgs.writeText "idr-mesh-roll-${name}.json" (builtins.toJSON {
      inherit (service.rolling) drainSeconds admissionTimeoutSeconds restartCheck;
      waitForRollout = service.rolling.wait;
      generation = generation name;
    });
  # All commands in the stable drain unit use the active /etc entry point.
  # A package-only deploy must not independently restart its stop hook.
  turn = "${setupExe} turn";
  template = description: command: {
    inherit description;
    enableDefaultPath = false;
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${turn} ${command} %i";
    };
  };
  profiles = lib.mapAttrs configFor enabled;
in {
  config = lib.mkIf config.idr.mesh.enable {
    assertions = lib.concatLists (lib.mapAttrsToList (name: service: [
        {
          assertion = service.rolling.wait || !config.systemd.services.${name}.reloadIfChanged;
          message = "idr.mesh.rolling.wait = false on ${name} needs a restart-managed service; use reloadTriggers for settings applied by reload.";
        }
        {
          # Their start runs the readiness ExecStartPost while the program
          # still sets up its credentials.
          assertion = !(lib.elem (config.systemd.services.${name}.serviceConfig.Type or "simple") ["simple" "idle"]);
          message = "idr.mesh.rolling on ${name} needs a service type other than simple or idle, such as exec.";
        }
        {
          # Its credential tells what the invocation started with.
          assertion = lib.all (value: lib.elem value [false "no" "extensions" ""]) (lib.toList (config.systemd.services.${name}.serviceConfig.RefreshOnReload or []));
          message = "idr.mesh.rolling on ${name} needs RefreshOnReload to leave its credentials as the invocation started with them.";
        }
      ])
      enabled);

    environment.etc = lib.mapAttrs' (name: file:
      lib.nameValuePair "idr-mesh/rolling/${name}.json" {source = file;})
    profiles;
    # Loaded with the unit, so an invocation keeps the definition that it
    # started with.
    systemd.packages = lib.mapAttrsToList (name: digest:
      pkgs.writeTextDir "etc/systemd/system/${name}.service.d/idr-mesh-roll.conf" ''
        [Service]
        LoadCredential=idr-mesh-roll:${digest}
      '')
    digests;
    systemd.tmpfiles.rules =
      ["d /run/idr-mesh-roll 0755 root root -"]
      ++ map (name: "d /run/idr-mesh-roll/${name} 0755 root root -") (lib.attrNames enabled);

    # Host root and module-provided root controllers can ask for maintenance
    # from inside a workload namespace. Credentials stay with the agent user.
    systemd.sockets.idr-mesh-turn = {
      description = "Mesh service maintenance turns";
      wantedBy = ["sockets.target"];
      socketConfig = {
        ListenStream = "/run/idr-mesh-turn.sock";
        SocketMode = "0600";
        Accept = true;
      };
    };
    systemd.services =
      {
        "idr-mesh-turn@" = physical.client {
          description = "Process one local mesh turn request";
          after = meshEtcd.targets;
          serviceConfig = {
            # Root only reads: the agent's registration markers, which its
            # preserved runtime directory keeps below /run/private, and this
            # host's mesh login credentials. The request can never specify an
            # endpoint or a credential file.
            ExecStart = "${turn} serve ${meshEtcd.clusters}";
            StandardInput = "socket";
            StandardOutput = "socket";
            StandardError = "journal";
            NoNewPrivileges = true;
            CapabilityBoundingSet = "CAP_DAC_READ_SEARCH";
            RuntimeMaxSec = "60s";
          };
        };
      }
      // lib.optionalAttrs (enabled != {}) {
        "idr-mesh-drain@" = {
          description = "Coordinate stopping mesh workload %i";
          # Only for an invocation that started with its rollouts, whose
          # readiness the agent publishes.
          unitConfig.ConditionPathExists = "/run/credentials/%i.service/idr-mesh-roll";
          partOf = ["%i.service"];
          after = ["%i.service" "idr-mesh-turn.socket"];
          wants = ["idr-mesh-turn.socket"];
          enableDefaultPath = false;
          restartIfChanged = false;
          stopIfChanged = false;
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
            ExecStart = "${turn} arm %i";
            ExecStop = "${turn} drain %i";
            ExecStopPost = "${turn} guard %i";
            # Admission and routing grace have distinct, per-workload deadlines.
            # The target's TimeoutStopSec only begins after this hook finishes.
            TimeoutStopSec = "infinity";
          };
        };
        "idr-mesh-roll-finish@" = template "Reconcile the mesh turn for %i" "finish";
        "idr-mesh-roll-failed@" = template "Report the outcome of a mesh rollout of %i" "verdict";
      }
      // lib.mapAttrs (name: service: {
        wants = ["idr-mesh-drain@${name}.service"];
        restartIfChanged = lib.mkIf (!service.rolling.wait) false;
        serviceConfig.ExecStartPost = lib.mkAfter ["${lib.getExe (pkgs.callPackage ./readiness {})} wait /run/idr-mesh-readiness/${name}/status.json"];
      })
      enabled
      // lib.mapAttrs' (name: _:
        lib.nameValuePair "idr-mesh-roll-request-${name}" {
          description = "Stage background rollout of ${name}";
          wantedBy = ["multi-user.target"];
          restartTriggers = [profiles.${name}];
          stopIfChanged = false;
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
            ExecStart = "${turn} stage ${name}";
          };
        })
      deferred
      // lib.mapAttrs' (name: _:
        lib.nameValuePair "idr-mesh-roll-worker-${name}" {
          description = "Apply staged mesh rollouts of ${name}";
          wantedBy = ["multi-user.target"];
          after = ["idr-mesh-turn.socket"];
          stopIfChanged = false;
          # A private mount namespace hides other units' credentials. Without
          # the running generation the worker requests a needless restart.
          serviceConfig = hardening.hostMounts {
            ExecStart = "${turn} worker ${name}";
            Restart = "always";
            RestartSec = 2;
            CapabilityBoundingSet = "CAP_DAC_READ_SEARCH";
            RestrictAddressFamilies = ["AF_UNIX"];
            RestrictNamespaces = true;
            SystemCallFilter = import ../systemd/service-syscalls.nix;
          };
        })
      deferred;
  };
}
