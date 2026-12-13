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
  # Steps that a workload's start needs leave a file here while they have
  # succeeded: its preparation, its DNS link, its publish link, its firewall
  # and its IPv4 placeholder, if it has one. The workload's start reads them first, so
  # that without one it fails and, as any failure of its own, repeats.
  # Reloads and stops read none, so that a running workload reloads and
  # drains while a link is down. Its namespace needs no file: the workload
  # already joins it.
  steps = "/run/idr-mesh-steps";
  stepFiles = service: owner:
    lib.optional owner "prepared"
    ++ ["dns-link" "publish" "firewall"]
    ++ lib.optional service.ipv4Placeholder "ipv4"
    ++ lib.optional (owner && service.tls.caSecret != null) "tls";
  marked = step: "${pkgs.coreutils}/bin/install -D --mode=0644 /dev/null ${steps}/%i/${step}";
  unmarked = step: "${pkgs.coreutils}/bin/rm --force ${steps}/%i/${step}";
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
        lib.genAttrs service.networkUnits (unit: let
          # Sharing the network gives no access to the owner's files.
          owner = !(service.joined ? ${unit});
          prepare = lib.optional owner "idr-mesh-prepare@${name}.service";
        in {
          environment = lib.optionalAttrs owner (lib.genAttrs ["SSL_CERT_FILE" "NIX_SSL_CERT_FILE" "REQUESTS_CA_BUNDLE" "NODE_EXTRA_CA_CERTS"] (_: lib.mkDefault bundle));
          # Each start, also a restart, prepares the files first. A workload
          # stops only when someone stops it: it restarts after every exit, as
          # modular services do, also when a step that it needs failed, and
          # with no limit. It wants those steps: a start that fails for a
          # required unit is never repeated.
          wants = prepare;
          after = prepare;
          # A deployment that changes the workload restarts it in one job, so
          # that its namespace stays, with its key, which the peers accept, and
          # its links. Stopped first, the workload would leave the namespace
          # unneeded, and peers would refuse the new one's key until they learn
          # it.
          stopIfChanged = lib.mkDefault false;
          unitConfig.StartLimitIntervalSec = 0;
          serviceConfig = {
            Restart = lib.mkDefault "always";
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
          serviceConfig = {
            Type = "oneshot";
            ExecStartPre = unmarked "prepared";
            ExecStart = "${setupExe} ctl prepare %i";
            ExecStartPost = marked "prepared";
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
          serviceConfig = {
            Type = "oneshot";
            ExecCondition = "${systemctl} is-active --quiet %i.service";
            # Fails rather than cancel a stop that is queued meanwhile.
            ExecStart = "${systemctl} --no-block --job-mode=fail reload %i.service";
          };
        };
        # Applies a deployment's configuration and system certificates to the
        # files of running workloads, also of one that no longer follows or
        # trusts any value.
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
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
            ExecStart = "${setupExe} ctl refresh";
            TimeoutStartSec = "15min";
            Restart = "on-failure";
            RestartSec = "30s";
          };
        };
      };
  };
}
