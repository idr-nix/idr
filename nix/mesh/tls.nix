# A mesh service with idr.mesh.tls.caSecret has a CA of its own, which its
# instances share as the value ca, and certificates that the CA signs. As
# root and on the host, before each start of the workload, each day, and
# when the shared CA changes, idr-mesh-ca keeps the CA and issues the
# certificates into a directory that the workload sees as /run/idr-mesh/tls
# and that its group reads. A workload whose certificates changed is reloaded
# or restarted, as the service chooses; one that is not running is left alone.
{
  meshServices,
  identity,
  shared,
}: {
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.idr.mesh;
  systemctl = lib.getExe' config.systemd.package "systemctl";
  ca = lib.getExe (pkgs.callPackage ./ca {});
  invalidate = pkgs.writers.writeNu "idr-mesh-step-result" (builtins.readFile ./step-result.nu);
  # A process can have read the previous certificates while its unit still
  # starts. Before that, the unit has no main process.
  started = pkgs.writers.writeNu "idr-mesh-tls-started" ''
    def main [unit: string] {
      let shown = ^${systemctl} show --property=ActiveState,MainPID $unit | lines
      if ("ActiveState=active" not-in $shown) and ("MainPID=0" in $shown) { exit 1 }
    }
  '';
  issuers = lib.filterAttrs (_: service: service.tls.caSecret != null) meshServices;
  issuedDirectory = name: "/var/lib/idr-mesh/tls/issued/${name}";
  # A group's name has at most 31 characters.
  group = name:
    if lib.stringLength name <= 18
    then "idr-mesh-tls-${name}"
    else "idr-mesh-tls-${lib.substring 0 18 (builtins.hashString "sha256" name)}";
  renewed = name: "idr-mesh-tls-renewed@${name}.service";
  settings = name: service:
    builtins.toJSON ({
        unit = name;
        secret = toString service.tls.caSecret.path;
        current = "${shared name service}/values/${service.id}/ca.json";
        relied = "${shared name service}/relied/ca.json";
        proposal = "${shared name service}/proposals/ca.json";
        drafts = "/var/lib/idr-mesh/drafts";
        mesh = "/etc/idr-mesh/bin/idr-mesh";
        state = "/var/lib/idr-mesh-ca/tls/${name}/${identity service}";
        issuedDirectory = issuedDirectory name;
        group = group name;
        issued =
          lib.mapAttrsToList (label: certificate: {
            inherit label;
            inherit (certificate) names days;
            # The identity that the certificate carries, if any.
            spiffe = certificate.spiffeId;
            certificate = "${issuedDirectory name}/${label}.pem";
            key = "${issuedDirectory name}/${label}.key";
          })
          service.tls.certificates;
      }
      // lib.optionalAttrs service.tls.limitNames {
        limit = lib.unique (lib.concatMap (certificate: certificate.names) (lib.attrValues service.tls.certificates));
      }
      // lib.optionalAttrs (service.tls.onRenew != "none") {
        renewed = [systemctl "--no-block" "start" (renewed name)];
      });
in {
  config = lib.mkIf (cfg.enable && issuers != {}) {
    # A reload that the unit cannot do would leave it with the certificate it
    # started with, past its end.
    assertions =
      lib.mapAttrsToList (name: service: {
        assertion =
          service.tls.onRenew
          != "reload"
          || toString (config.systemd.services.${name}.serviceConfig.ExecReload or "") != ""
          # Such a unit reloads at a signal.
          || (config.systemd.services.${name}.serviceConfig.Type or "") == "notify-reload";
        message = "idr.mesh.tls.onRenew of ${name} is reload, but its unit has no reload command: give it one, or set onRenew to restart, or to none for a program that follows its certificate files.";
      })
      issuers;
    idr.privateGroups =
      lib.mapAttrsToList (name: _: {
        name = group name;
        owner = "mesh TLS of ${name}";
      })
      issuers;
    environment.etc = lib.mapAttrs' (name: service:
      lib.nameValuePair "idr-mesh/tls/${name}/certificates.json" {text = settings name service;})
    issuers;
    # Also when the passphrase itself changes.
    idr.secrets-restarts =
      lib.mapAttrsToList (name: service: {
        service = "idr-mesh-tls-configured@${name}";
        target = service.tls.caSecret.restartTarget;
      })
      issuers;
    systemd.services =
      lib.concatMapAttrs (name: service:
        lib.genAttrs ([name] ++ map (unit: "${name}-${unit}") service.units) (_: {
          wants = ["idr-mesh-tls@${name}.service"];
          after = ["idr-mesh-tls@${name}.service"];
          serviceConfig = {
            SupplementaryGroups = [(group name)];
            BindReadOnlyPaths = ["${issuedDirectory name}:/run/idr-mesh/tls"];
          };
        })
        // {
          # A deployment that changes what is issued applies to a running
          # workload before it reloads the workload, whose new configuration
          # can name a new certificate. A new certificate reloads the workload
          # too, for which the resolver has loaded the new names.
          "idr-mesh-tls-configured@${name}" = {
            description = "Apply the certificate settings of ${name}";
            wantedBy = ["multi-user.target" "sysinit-reactivation.target"];
            before = ["sysinit-reactivation.target"];
            restartTriggers = [config.environment.etc."idr-mesh/tls/${name}/certificates.json".source];
            wants = [service.tls.caSecret.restartTarget];
            after = [service.tls.caSecret.restartTarget "idr-network-dns-zones.service"];
            serviceConfig = {
              Type = "oneshot";
              RemainAfterExit = true;
              # Always succeeds, so that it stays active and a changed
              # passphrase restarts it; whether the workload runs is asked each
              # time. A certificate that takes long must not hold up a
              # deployment.
              ExecStart = "-${pkgs.coreutils}/bin/timeout 30 ${systemctl} start idr-mesh-tls-apply@${name}.service idr-mesh-settled@${name}.service";
            };
          };
          "idr-mesh-tls-apply@${name}" = {
            description = "Issue the certificates of ${name} again";
            unitConfig.StartLimitIntervalSec = 0;
            serviceConfig = {
              Type = "oneshot";
              ExecCondition = "${systemctl} is-active --quiet ${name}.service";
              ExecStart = "${systemctl} start idr-mesh-tls@${name}.service";
            };
          };
          # Reloads or restarts a running workload, and starts none; it fails
          # rather than cancel a stop that is queued meanwhile. Its failure is
          # nobody else's.
          "idr-mesh-tls-renewed@${name}" = lib.mkIf (service.tls.onRenew != "none") {
            description = "Have ${name} read its renewed certificates";
            unitConfig.StartLimitIntervalSec = 0;
            serviceConfig = {
              Type = "oneshot";
              ExecCondition =
                if service.tls.onRenew == "restart"
                then "${started} ${name}.service"
                else "${systemctl} is-active --quiet ${name}.service";
              # Every unit of the workload may hold the certificates.
              ExecStart = map (unit: "-${systemctl} --no-block --job-mode=fail ${
                if service.tls.onRenew == "restart"
                then "try-restart"
                else "reload"
              } ${unit}.service") ([name] ++ map (unit: "${name}-${unit}") service.units);
            };
          };
        })
      issuers
      // {
        # No RemainAfterExit: every start of the workload runs it again. It runs
        # before the mesh waits for the certificates that the workload trusts:
        # two services that trust each other would else wait for one another.
        # It creates the workload's directories itself.
        "idr-mesh-tls@" = {
          description = "CA and certificates of %i";
          wants = ["idr-mesh-netd.socket"];
          after = ["idr-mesh-netd.socket"];
          before = ["idr-mesh-prepare@%i.service"];
          unitConfig = {
            # The timer and the path also exist for a disabled workload.
            ConditionPathExists = "/etc/idr-mesh/enabled/%i";
            StartLimitIntervalSec = 0;
          };
          serviceConfig = {
            Type = "oneshot";
            # The shared CA can trigger a second run while a workload
            # starts. Only a failed run invalidates the previous success.
            ExecStartPre = "/etc/idr-mesh/bin/idr-mesh ctl ensure %i";
            ExecStopPost = "${invalidate} /run/idr-mesh-steps/%i/tls";
            ExecStart = "${ca} certificates /etc/idr-mesh/tls/%i";
            ExecStartPost = [
              "${pkgs.coreutils}/bin/touch /run/idr-mesh-steps/%i/tls"
              # Tells the mesh which CA the instance issues with.
              "${ca} report /etc/idr-mesh/tls/%i"
            ];
            TimeoutStartSec = "5min";
          };
        };
      };
    systemd.timers = lib.mapAttrs' (name: _:
      lib.nameValuePair "idr-mesh-tls@${name}" {
        description = "Daily renewal of the certificates of ${name}";
        wantedBy = ["timers.target"];
        timerConfig = {
          OnCalendar = "daily";
          RandomizedDelaySec = "1h";
        };
      })
    issuers;
    # The shared CA changed, as when another instance replaced it: issue with it.
    systemd.paths = lib.mapAttrs' (name: service:
      lib.nameValuePair "idr-mesh-tls@${name}" {
        description = "Shared CA of ${name}";
        wantedBy = ["paths.target"];
        # Also when every peer relies on the current CA: the older ones go.
        pathConfig.PathChanged = [
          "${shared name service}/values/${service.id}/ca.json"
          "${shared name service}/relied/ca.json"
        ];
      })
    issuers;
  };
}
