# Root's parts of the certificates that the machine's workloads get from
# step-ca: the files' directories and groups, and the units that tell the
# files' followers of a renewed certificate.
top: {
  config,
  lib,
  options,
  pkgs,
  ...
}: let
  parts = import ./parts.nix {inherit top lib;};
  certificates = top.idr-lib.concatMapServices (unit: service:
    lib.optionals ((service.idr or {}) ? certificates) (map (it: it // {owner = unit;}) (parts.list unit service.idr.certificates)))
  config.system.services;
  owners = lib.unique (map (it: it.owner) certificates);
  # The units that write the certificates that each service uses. A service in
  # the network of another one can use that one's.
  writers = lib.listToAttrs (lib.concatMap (it: map (file: lib.nameValuePair file "${parts.unit it.owner}.service") (lib.attrValues it.files)) certificates);
  consumers = lib.listToAttrs (top.idr-lib.concatMapServices (unit: service: let
      paths = lib.unique (lib.filter (path: writers ? ${path}) (map (secret: toString secret.path) service.idr.secrets-used));
    in [
      (lib.nameValuePair unit {
        collector = service.idr.telemetry.collector.enable or false;
        inherit paths;
        after = lib.unique (map (path: writers.${path}) paths);
      })
    ])
    config.system.services);
  reads = _: consumer: consumer.paths != [];
  readers = lib.filterAttrs reads consumers;
  # A collector builds its own configuration, including its secrets, from
  # this list. Reserve its possible helper name without evaluating its inputs.
  monitored = lib.filterAttrs (unit: consumer: consumer.collector || reads unit consumer) consumers;
  # A caller that starts a job itself may need its result. In particular,
  # systemctl start --wait would count a skipped run as a success.
  automatic = unit: lib.elem "multi-user.target" config.systemd.services.${unit}.wantedBy;
  pending = unit: "${unit}-first-certificate";
  # The usual renewal notification only restarts active units. A skipped
  # start needs a start of its own, even if a notification was missed.
  resume = pkgs.writers.writeNu "idr-first-certificate" ''
    def main [unit: string, ...files: string] {
      while ($files | any {|file| not ($file | path exists) }) { sleep 5sec }
      ^${config.systemd.package}/bin/systemctl --no-block --job-mode=fail start -- $unit
    }
  '';
  files = it: lib.mapAttrsToList (which: _: it.certificate.${which}) it.files;
in {
  key = toString ./nixos-module.nix;
  # A workload's certificates are named after its unit.
  imports = [top.self.modules.nixos.systemd];

  config = lib.mkIf (certificates != []) (lib.mkMerge [
    (lib.optionalAttrs (options ? idr.telemetry) {
      idr.telemetry.helperUnits = lib.mkMerge [
        (lib.mapAttrs (_: lib.concatMap (it: ["${it.renewed}.path" "${it.renewed}.service"])) (lib.groupBy (it: it.owner) certificates))
        (lib.mapAttrs (unit: _: ["${pending unit}.service"]) monitored)
      ];
    })
    # A workload starts with the certificate that it has.
    (lib.optionalAttrs (options.environment ? persistence) {
      # On the first live switch local-fs.target is already up. A later
      # bind mount would hide the directories that tmpfiles just created.
      systemd.services.systemd-tmpfiles-resetup.unitConfig.RequiresMountsFor =
        lib.mkIf (config.idr.preset.impermanence.enable or false) [parts.root];
      environment.persistence = lib.mkIf (config.idr.preset.impermanence.enable or false) {
        ${config.idr.preset.impermanence.persistDir or "/persist"}.directories = [
          {
            directory = parts.root;
            user = "root";
            group = "root";
            mode = "0755";
          }
        ];
      };
    })
    {
      idr.secrets-local-files = lib.concatMap (it: lib.attrValues it.files) certificates;
      idr.privateGroups =
        map (it: {
          name = it.group;
          owner = "certificate ${it.key} of ${it.owner}";
        })
        certificates;
      systemd.tmpfiles.settings = {
        # The link in place of a directory that the group may write to.
        idr-secrets = lib.listToAttrs (map (it: lib.nameValuePair "${it.directory}/current" (lib.mkForce {})) certificates);
        idr-certificates =
          lib.genAttrs ([parts.root] ++ map parts.directory owners) (_: {
            d = {
              user = "root";
              group = "root";
              mode = "0755";
            };
          })
          // lib.listToAttrs (map (it:
            lib.nameValuePair it.directory {
              d = {
                user = "root";
                inherit (it) group;
                mode = "2750";
              };
            })
          certificates);
      };
      systemd.paths = lib.listToAttrs (map (it:
        lib.nameValuePair it.renewed {
          wantedBy = ["multi-user.target"];
          pathConfig.PathChanged = "${it.directory}/.renewed";
        })
      certificates);
      systemd.services =
        lib.mapAttrs (unit: reader: {
          inherit (reader) after;
          wants = lib.optional (automatic unit) "${pending unit}.service";
          unitConfig.ConditionPathExists = lib.mkIf (automatic unit) reader.paths;
        })
        readers
        // lib.mapAttrs' (unit: reader:
          lib.nameValuePair (pending unit) {
            enable = automatic unit;
            description = "Start ${unit} when its first certificates arrive";
            inherit (reader) after;
            before = ["${unit}.service"];
            partOf = ["${unit}.service"];
            # Only if the writer's initial attempt left a file missing.
            unitConfig.ConditionPathExists = map (path: "|!${path}") reader.paths;
            serviceConfig = top.idr-lib.hardening.service {
              Type = "exec";
              # Root starts the waiting service.
              DynamicUser = false;
              PrivateNetwork = true;
              RestrictAddressFamilies = ["AF_UNIX"];
              ExecStart = lib.escapeShellArgs ([resume "${unit}.service"] ++ reader.paths);
            };
          })
        readers
        // lib.listToAttrs (map (it:
          lib.nameValuePair it.renewed {
            description = "Reload and restart for the renewed certificate ${it.key} of ${it.owner}";
            wants = ["idr-secrets-certificates.service"];
            path = [config.systemd.package];
            serviceConfig = top.idr-lib.hardening.service {
              Type = "oneshot";
              DynamicUser = false;
              PrivateNetwork = true;
              RestrictAddressFamilies = ["AF_UNIX"];
              ExecStart = top.idr-lib.tellSecretFollowers pkgs {
                name = it.renewed;
                secrets = files it;
                restarted = config.idr.secrets-restarted;
              };
            };
          })
        certificates);
    }
  ]);
}
