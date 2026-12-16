# Every mesh workload has a directory below /var/lib/idr-mesh/shared, on disk
# rather than in memory and emptied at boot, which netd
# writes, for the values that its service shares, that it reads from peers, or
# whose certificates it trusts. Before the workload starts, netd removes the
# values that it no longer follows and the certificates that it no longer
# trusts, and the start waits a while for certificates that it trusts but are
# missing. The workload sees its values, read-only, as /run/idr-mesh/shared,
# and is reloaded when they change, if it can be. It sees its trust bundle,
# the system's certificates and those it trusts, as /etc/ssl/certs. Every
# workload has both from its start, so a running one that cannot be
# restarted, as Envoy, gains values and trust by a reload.
{
  directory,
  hardening,
  setupExe,
  meshServices,
}: {
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.idr.mesh;
  systemctl = lib.getExe' config.systemd.package "systemctl";
  bundle = "/etc/ssl/certs/ca-certificates.crt";
  # The main unit checks these results on every start. A failure
  # there lets systemd retry the prerequisites with the application.
  # Reloading or draining an existing process needs no new setup.
  steps = "/run/idr-mesh-steps";
  stepFiles = service: owner:
    lib.optional owner "prepared"
    ++ ["firewall"]
    ++ lib.optional service.ipv4Placeholder "ipv4"
    ++ lib.optional (owner && service.tls.caSecret != null) "tls";
  # The files of the certificates that each workload trusts.
  trusted = lib.filterAttrs (_: files: files != []) (lib.mapAttrs (name: service:
    lib.concatLists (lib.mapAttrsToList (id: peer: map (value: "${directory name service}/trust/${id}/${value}.pem") peer.trust) service.peers))
  meshServices);
  # A timed-out systemctl leaves its jobs queued. Starting prepare@ here
  # would hold up the workload's reload for the full startup wait.
  fetchTrust = pkgs.writers.writeNu "idr-mesh-trust-configured" ''
    let lacking = ${builtins.toJSON trusted} | transpose name files
      | where {|workload| $workload.files | any {|file| not ($file | path exists) } }
    if ($lacking | is-empty) { return }
    let states = ^${systemctl} is-active ...($lacking.name | each {|name| $"($name).service" }) | complete | get stdout | lines
    let running = $lacking | zip $states | where {|pair| $pair.1 in [active reloading] } | each { first }
    if ($running | is-empty) { return }
    ^${systemctl} reload idr-mesh-agent.service | complete | ignore

    # Leave time for netd to finish writing the bundle and queuing reloads.
    mut pending = $running.files | flatten
    for _ in 1..50 {
      $pending = $pending | where {|file| not ($file | path exists) }
      if ($pending | is-empty) { break }
      sleep 500ms
    }
    $running.name | par-each --threads 8 {|name| ^${setupExe} ctl ensure $name | complete | ignore } | ignore
    let settled = $running.name | each {|name| $"idr-mesh-settled@($name).service" }
    ^${systemctl} start ...$settled | complete | ignore
  '';
  invalidate = pkgs.writers.writeNu "idr-mesh-step-result" (builtins.readFile ./step-result.nu);
in {
  config = lib.mkIf cfg.enable {
    systemd.tmpfiles.rules =
      # Root writes a value to propose in drafts, on the same filesystem as
      # where it then moves it. Services keep the keys of their certificate
      # authorities across boots.
      [
        "d /var/lib/idr-mesh 0755 root root -"
        "d /var/lib/idr-mesh/shared 0755 root root -"
        "d /var/lib/idr-mesh/drafts 0700 root root -"
        "d /var/lib/idr-mesh-ca 0700 root root -"
        "d ${steps} 0755 root root -"
      ]
      ++ map (name: "d ${steps}/${name} 0755 root root -") (lib.attrNames meshServices);
    systemd.services =
      lib.concatMapAttrs (name: service:
        lib.genAttrs service.networkUnits (unit: {options, ...}: let
          settings = (lib.mergeDefinitions [] (lib.types.lazyAttrsOf lib.types.str) options.serviceConfig.definitionsWithLocations).mergedValue;
          # Sharing the network gives no access to the owner's files.
          owner = !(service.joined ? ${unit});
          prepare = lib.optional owner "idr-mesh-prepare@${name}.service";
        in {
          environment = lib.optionalAttrs owner (lib.genAttrs ["SSL_CERT_FILE" "NIX_SSL_CERT_FILE" "REQUESTS_CA_BUNDLE" "NODE_EXTRA_CA_CERTS"] (_: lib.mkDefault bundle));
          # Long-running workloads retry failed preparation steps. A failed
          # required dependency would cancel the job before it could retry.
          wants = prepare;
          after = prepare;
          # Rolling admission needs the stop and the replacement to
          # belong to a single restart job.
          stopIfChanged = lib.mkDefault false;
          unitConfig.StartLimitIntervalSec = 0;
          serviceConfig = {
            Restart = lib.mkDefault (
              if (settings.Type or null) == "oneshot"
              then "no"
              else "always"
            );
            ExecStartPre = lib.mkBefore ["${pkgs.coreutils}/bin/cat ${lib.concatMapStringsSep " " (step: "/run/idr-mesh/steps/${step}") (stepFiles service owner)}"];
            BindReadOnlyPaths =
              lib.optionals owner [
                "${directory name service}/values:/run/idr-mesh/shared"
                # Optional: a reload of a workload started before these existed
                # must not fail.
                "-${directory name service}/peers:/run/idr-mesh/peers"
                "-${directory name service}/host:/run/idr-mesh/host"
                # Required with leases: a workload that would miss them fails to
                # start, until netd creates the directory.
                "${lib.optionalString (service.leases == []) "-"}${directory name service}/leases:/run/idr-mesh/leases"
                "${directory name service}/certs:/etc/ssl/certs"
                "${directory name service}/certs:/etc/pki/tls/certs"
                "-${directory name service}/trust:/run/idr-mesh/trust"
              ]
              ++ [
                "${steps}/${name}:/run/idr-mesh/steps"
              ];
          };
        }))
      meshServices
      // lib.mapAttrs' (name: _:
        lib.nameValuePair "idr-mesh-prepare@${name}" {
          overrideStrategy = "asDropin";
          after = ["idr-mesh-netns@${name}.service"];
        }) (lib.filterAttrs (_: service: service.nameFile != null) meshServices)
      # A deployment takes a unit that is reloading for a stopped one, and does
      # not see its own reload of the unit fail. What obtains certificates
      # before a deployment's reloads therefore waits for the reload that they
      # cause: this start comes after all these units' jobs.
      // lib.mapAttrs' (name: service:
        lib.nameValuePair "idr-mesh-settled@${name}" {
          description = "Wait until ${name} has loaded its certificates";
          after =
            map (step: "idr-mesh-${step}@${name}.service") ["prepare" "reload" "tls-apply" "tls-renewed"]
            ++ map (unit: "${unit}.service") ([name] ++ map (unit: "${name}-${unit}") service.units);
          serviceConfig = {
            Type = "oneshot";
            ExecStart = "${pkgs.coreutils}/bin/true";
          };
        }) (lib.filterAttrs (name: service: trusted ? ${name} || service.tls.caSecret != null) meshServices)
      // {
        # What the mesh writes for workloads is as short-lived as files in
        # /run, without taking memory: removed once at each boot, before
        # anything is written there, and never at a deployment or while a
        # workload has its namespace. /run is new
        # at each boot, so the file there says that it was done.
        idr-mesh-clear = {
          description = "Remove the mesh's files of the previous boot";
          wantedBy = ["sysinit.target"];
          after = ["local-fs.target"];
          before = ["systemd-tmpfiles-setup.service" "sysinit.target" "shutdown.target"];
          conflicts = ["shutdown.target"];
          unitConfig = {
            DefaultDependencies = false;
            ConditionPathExists = "!/run/idr-mesh-cleared";
            # Never under workloads: a machine that runs some when this unit
            # first arrives, by a deployment, is left alone until it boots.
            ConditionPathExistsGlob = "!/run/idr-mesh-netns/*";
            # Also when the directory is a filesystem of its own.
            RequiresMountsFor = "/var/lib/idr-mesh";
          };
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
            ExecStart = [
              "${pkgs.coreutils}/bin/install --directory --mode=0755 /var/lib/idr-mesh"
              # What is in it, not the directory, which may be a mount.
              "${pkgs.findutils}/bin/find /var/lib/idr-mesh -mindepth 1 -delete"
              # Itself, as when the mesh is first enabled on a running machine,
              # where the directories were made before this ran.
              "${pkgs.coreutils}/bin/install --directory --mode=0755 /var/lib/idr-mesh /var/lib/idr-mesh/shared"
              "${pkgs.coreutils}/bin/install --directory --mode=0700 /var/lib/idr-mesh/drafts"
              "${pkgs.coreutils}/bin/touch /run/idr-mesh-cleared"
            ];
          };
        };
        # Run on the host, apart from the workload's environment and sandbox,
        # before each start of the workload: no RemainAfterExit, so a start
        # always runs it again. netd removes the values that the workload no
        # longer follows and the certificates it no longer trusts, and this
        # waits up to two minutes for certificates it trusts but are missing.
        "idr-mesh-prepare@" = {
          description = "Mesh shared values and trust bundle for %i";
          wants = ["idr-mesh-netd.socket"];
          after = ["idr-mesh-netd.socket"];
          unitConfig.StartLimitIntervalSec = 0;
          serviceConfig = hardening.local {
            Type = "oneshot";
            DynamicUser = false;
            ReadWritePaths = ["${steps}/%i"];
            # The workload reads the marker before it starts.
            UMask = "0022";
            ExecStart = "${setupExe} ctl prepare %i";
            ExecStartPost = "${pkgs.coreutils}/bin/touch ${steps}/%i/prepared";
            ExecStopPost = "${invalidate} ${steps}/%i/prepared";
            TimeoutStartSec = "3min";
          };
        };
        # netd starts it when a value that the workload sees changes. It
        # reloads a running workload, never restarts one, and one that is
        # starting once it has started. Not waiting for the reload lets netd's
        # next change start it again.
        "idr-mesh-reload@" = {
          description = "Reload %i for changed shared values";
          after = ["%i.service"];
          unitConfig.StartLimitIntervalSec = 0;
          serviceConfig = hardening.local {
            Type = "oneshot";
            DynamicUser = false;
            ExecCondition = "${systemctl} is-active --quiet %i.service";
            # Fails rather than cancel a stop that is queued meanwhile.
            ExecStart = "${systemctl} --no-block --job-mode=fail reload %i.service";
          };
        };
        # A deployment's reload of a running workload can read the certificate
        # of a peer that it newly trusts, so the agent fetches a missing one
        # first. A peer that has none yet must not hold up a deployment for long.
        idr-mesh-trust-configured = lib.mkIf (trusted != {}) {
          description = "Fetch the certificates that running workloads newly trust";
          wantedBy = ["multi-user.target" "sysinit-reactivation.target"];
          before = ["sysinit-reactivation.target"];
          after = ["idr-network-dns-zones.service"];
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
            ExecStart = "${pkgs.coreutils}/bin/timeout 30 ${fetchTrust}";
            SuccessExitStatus = "124";
          };
        };
        # Applies a deployment's configuration and system certificates to the
        # files of running workloads, also of one that no longer follows or
        # trusts any value, and moves their transports out of the ports that a
        # changed range leaves out.
        idr-mesh-shared-refresh = {
          description = "Mesh shared values and trust bundles of the current configuration";
          wantedBy = ["multi-user.target"];
          wants = ["idr-mesh-netd.socket"];
          after = ["idr-mesh-netd.socket"];
          restartTriggers =
            [config.environment.etc."idr-mesh/services.json".source]
            # A VM that uses its host's certificates has no such file.
            ++ lib.optional (config.environment.etc ? "ssl/certs/ca-certificates.crt") config.environment.etc."ssl/certs/ca-certificates.crt".source;
          unitConfig.StartLimitIntervalSec = 0;
          serviceConfig = hardening.local {
            Type = "oneshot";
            DynamicUser = false;
            RemainAfterExit = true;
            ExecStart = [
              "${setupExe} ctl refresh"
              # A transport may have held a changed health port until now.
              "${systemctl} start idr-mesh-health.socket"
            ];
            TimeoutStartSec = "15min";
            Restart = "on-failure";
            RestartSec = "30s";
          };
        };
      };
  };
}
