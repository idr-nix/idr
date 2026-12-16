{
  hardening,
  setupExe,
  meshServices,
  meshEtcd,
}: {
  config,
  lib,
  pkgs,
  ...
}: let
  enabled = lib.filterAttrs (_: service: service.rolling.enable) meshServices;
  timeout = config.idr.mesh.verificationTimeoutSeconds;
  active = lib.filterAttrs (name: _: config.systemd.services.${name}.enable) enabled;
  synchronous = lib.filterAttrs (_: service: service.rolling.wait == null) active;
  deferred = lib.filterAttrs (_: service: service.rolling.wait != null) enabled;
  verified = lib.filterAttrs (_: service: service.rolling.wait != 0) active;
  required = lib.filterAttrs (_: peer: peer.dependency != false);
  declared = lib.filterAttrs (_: service: required service.peers != {} || required service.links != {}) meshServices;
  consumers = lib.filterAttrs (name: _: config.systemd.services.${name}.enable) declared;
  conditional = removeAttrs declared (lib.attrNames deferred);
  # Units ordered after one that the deployment does not wait for would hold
  # it up all the same.
  dependentsOf = name: service: let
    own = lib.filterAttrs (unit: _: lib.hasPrefix "${name}-" unit) config.systemd.services;
    units = lib.filterAttrs (_: unit: unit.enable) own;
    item = key: {inherit key;};
  in
    lib.filter (unit: units ? ${unit}) (map (i: i.key) (builtins.genericClosure {
      startSet = map item ([name] ++ map (unit: "${name}-${unit}") service.dependents);
      operator = {key}: map item (lib.attrNames (lib.filterAttrs (_: unit: lib.elem "${key}.service" unit.after) units));
    }));
  order = import ./rolling-order.nix {
    inherit config lib pkgs deferred conditional;
    dependents = lib.concatLists (lib.mapAttrsToList dependentsOf declared);
  };
  handoff = config.idr.network.enable && lib.any (name: deferred ? ${name}) config.idr.network.publishedUnits;
  verification = pkgs.writeText "idr-mesh-verification.json" (builtins.toJSON (lib.mapAttrs (name: service: {
    inherit (service) ipv6Prefix id;
    verify = verified ? ${name};
    dependencies = lib.mapAttrs (_: peer: peer.dependency == "any") (required service.peers);
    dependents = dependentsOf name service;
    links = lib.mapAttrs' (_: link:
      lib.nameValuePair link.workload meshServices.${link.workload}.healthChecked)
    (required service.links);
  }) (verified // consumers)));
  longest = services:
    lib.foldl' lib.max 0 (lib.mapAttrsToList (_: service:
      service.rolling.admissionTimeoutSeconds + lib.defaultTo 0 service.rolling.wait)
    services);
  window = longest (lib.intersectAttrs deferred verified);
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
  generations = lib.mapAttrs (name: _:
    builtins.hashString "sha256" (lib.concatStringsSep "\n" (lib.filter
      (line: !(lib.any (directive: lib.hasPrefix "${directive}=" line) ignored))
      (outsideInstall (lib.splitString "\n" config.systemd.units."${name}.service".text)))))
  enabled;
  # The digest as a file of its own, which a drop-in, outside the unit text
  # that it digests, gives each invocation as its credential.
  digests = lib.mapAttrs (name: digest: pkgs.writeText "idr-mesh-roll-${name}-generation" digest) generations;
  configFor = name: service:
    pkgs.writeText "idr-mesh-roll-${name}.json" (builtins.toJSON {
      inherit (service.rolling) drainSeconds admissionTimeoutSeconds restartCheck;
      waitForRollout = service.rolling.wait == null;
      generation = generations.${name};
    });
  # All commands in the stable drain unit use the active /etc entry point.
  # A package-only deploy must not independently restart its stop hook.
  turn = "${setupExe} turn";
  # A private mount namespace would hide the running units' credentials,
  # which identify their generations.
  observer = settings:
    hardening.hostMounts ({
        Type = "oneshot";
        CapabilityBoundingSet = "CAP_DAC_READ_SEARCH";
        RestrictAddressFamilies = ["AF_UNIX"];
        RestrictNamespaces = true;
        SystemCallFilter = hardening.systemCallFilter;
      }
      // settings);
  template = description: command: {
    inherit description;
    enableDefaultPath = false;
    serviceConfig = observer {ExecStart = "${turn} ${command} %i";};
  };
  profiles = lib.mapAttrs configFor enabled;
in {
  # Only the switch of a machine with dependencies needs this patch.
  # The service definitions themselves may depend on pkgs, so selecting
  # an overlay from them would make the package set depend on itself.
  options.system.activatableSystemBuilderCommands = lib.mkOption {
    apply = commands:
      if !config.idr.mesh.enable || !config.system.switch.enable || consumers == {}
      then commands
      else let
        original = pkgs.switch-to-configuration-ng;
        patched = original.overrideAttrs (old: {
          patches = (old.patches or []) ++ [./switch-no-wait.patch];
        });
        withPatch = lib.replaceStrings [(lib.getExe original)] [(lib.getExe patched)] commands;
      in
        assert lib.assertMsg (withPatch != commands) "Cannot find switch-to-configuration in the system builder."; withPatch;
  };
  options.idr.mesh.verificationTimeoutSeconds = lib.mkOption {
    type = lib.types.ints.positive;
    default = 120;
    description = "Seconds a deployment waits for the replacements of healthy mesh services to pass their health checks after local startup.";
  };
  options.idr.mesh.rollingActivationSeconds = lib.mkOption {
    type = lib.types.nullOr lib.types.ints.positive;
    internal = true;
    readOnly = true;
    default =
      if !config.idr.mesh.enable || verified == {}
      then null
      else timeout + longest synchronous + window;
    description = "Time reserved for rolling restart admission, exit waits and verification when sizing deployment timeouts.";
  };
  config = lib.mkIf config.idr.mesh.enable {
    # Observe the old cluster while the switch still holds every unit up.
    system.preSwitchChecks.idr-mesh-health = lib.mkIf (active != {} || consumers != {}) ''
      if [ "$2" = test ] || [ "$2" = switch ]; then
        ${lib.getExe (pkgs.callPackage ./. {})} turn plan ${verification}
      fi
    '';
    assertions = lib.concatLists (lib.mapAttrsToList (name: service: [
        {
          assertion = service.rolling.wait == null || !config.systemd.services.${name}.reloadIfChanged;
          message = "A numeric idr.mesh.rolling.wait on ${name} needs a restart-managed service; use reloadTriggers for settings applied by reload.";
        }
        {
          # A failed exec must fail the start before a deployment continues.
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

    environment.etc =
      lib.mapAttrs' (name: file:
        lib.nameValuePair "idr-mesh/rolling/${name}.json" {source = file;})
      profiles
      // lib.optionalAttrs (deferred != {}) {
        "idr-mesh/deferred.json".text = builtins.toJSON (lib.mapAttrs (name: service: [generations.${name} service.rolling.wait]) (lib.intersectAttrs deferred active));
      };
    # Loaded with the unit, so an invocation keeps the definition that it
    # started with.
    systemd.packages =
      order.packages
      ++ lib.mapAttrsToList (name: digest:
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
    systemd.timers.idr-mesh-roll-retry = lib.mkIf (deferred != {}) {
      description = "Retry outstanding mesh restarts";
      timerConfig = {
        OnActiveSec = "30s";
        OnUnitInactiveSec = "30s";
        AccuracySec = "1s";
      };
    };
    systemd.generators = order.generators;
    systemd.services = lib.mkMerge [
      order.services
      {
        idr-mesh-roll-retry = lib.mkIf (deferred != {}) {
          description = "Apply pending mesh service definitions";
          after = ["idr-mesh-verify.service"];
          serviceConfig = observer {ExecStart = "${turn} retry";};
        };
        idr-mesh-verify = lib.mkIf (enabled != {}) {
          description = "Coordinate mesh restarts and verify readiness after deployment";
          wantedBy = lib.optional (active != {}) "multi-user.target";
          # A published receiver must have its restart queued before the
          # commit job can hand it a new port.
          before = lib.optional handoff "idr-network-commit.service";
          after =
            map (name: "${name}.service") (lib.attrNames (removeAttrs synchronous (lib.attrNames conditional)))
            ++ lib.optional (deferred != {} && config.idr.network.enable && !handoff) "idr-network-commit.service";
          # A switch that was cut short can leave this waiting for a start
          # that never finishes. The next one stops it for other definitions.
          restartTriggers = lib.optional (deferred != {}) config.environment.etc."idr-mesh/deferred.json".source;
          # A forced switch can skip all pre-switch checks. Still submit
          # changed definitions after systemd has reloaded the units.
          unitConfig.ConditionPathExists =
            if deferred == {}
            then "/run/idr-mesh-roll/verify.json"
            else "/run/nixos/switch-to-configuration.lock";
          serviceConfig = observer {
            ExecStart = "${turn} verify ${toString timeout}";
            # A fast exit can be followed by a long startup governed by
            # the workload's own TimeoutStartSec.
            TimeoutStartSec =
              if window == 0
              then timeout + 30
              else "infinity";
          };
        };
        # A stop hook waits for its answer, and holds up the targets meanwhile.
        "idr-mesh-turn@" = config.idr.mesh.etcdClient (lib.recursiveUpdate order.independent {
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
        });
        # Also on a machine without such workloads: a deployment that turns
        # off the last one's rollouts can find a turn that is still held.
        "idr-mesh-drain@" = lib.recursiveUpdate order.independent {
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
        "idr-mesh-roll-failed@" = order.independent // template "Report the outcome of a mesh rollout of %i" "verdict";
      }
      (lib.mapAttrs (name: service: {
          wants = ["idr-mesh-drain@${name}.service"];
          restartIfChanged = lib.mkIf (service.rolling.wait != null) false;
          # Direct publications bypass mesh discovery. Keep their handoff
          # behind the receiver's traffic checks.
          serviceConfig.ExecStartPost =
            lib.mkIf (lib.elem name config.idr.network.publishedUnits)
            (lib.mkAfter ["${lib.getExe (pkgs.callPackage ./readiness {})} wait /run/idr-mesh-readiness/${name}/status.json"]);
        })
        enabled)
    ];
  };
}
