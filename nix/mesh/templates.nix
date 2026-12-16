{
  top,
  setupExe,
  templates,
  templateProfiles,
  meshServices,
  trustOf,
}: {
  lib,
  config,
  ...
}: let
  inherit (lib) mkOption types;
  common = import ./common-options.nix {inherit top lib;};
  cfg = config.idr.mesh;
  template = {
    name,
    config,
    ...
  }: {
    options =
      common.service
      // {
        etcd = mkOption {
          type = types.nullOr types.str;
          default = null;
          description = "Mesh cluster for instances of this template. Null selects the machine's default cluster.";
        };
        peers = mkOption {
          type = types.attrsOf (types.submodule (peer: {
            options =
              (common.peer peer.config)
              // {
                module = mkOption {
                  type = types.deferredModule;
                  readOnly = true;
                  description = "Module for the peer service to import, with this template's service ID and preshared key source. It sets the importing service's `idr.mesh.id` to `<id>` by default.";
                };
              };
            config.module = {
              assertions = [
                {
                  assertion = peer.config.psk != null && peer.config.psk ? source;
                  message = "The peer module of ${name} requires a PSK with a secret source.";
                }
              ];
              idr.mesh.id = lib.mkDefault peer.name;
              idr.mesh.peers.${config.id}.psk = top.idr-lib.secretSourceOf peer.config.psk;
            };
          }));
          default = {};
          description = "WireGuard peers that instances may reach, by mesh service ID.";
        };
        pool = mkOption {
          type = types.strMatching "[a-zA-Z0-9_.-]+";
          default = name;
          defaultText = lib.literalMD "the template name";
          description = "Group of templates that share a local capacity reservation and a telemetry label.";
        };
        detailedMetrics = mkOption {
          type = types.bool;
          default = false;
          description = "Export metrics for individual instances as well as template totals.";
        };
      };
  };
  validate = name: t: let
    members = lib.attrValues t.peers;
    names = lib.concatMap (p: p.names) members;
  in [
    {
      assertion = builtins.match "[A-Za-z0-9][A-Za-z0-9_.-]{0,95}" name != null;
      message = "An idr.mesh.templates name must start with a letter or digit and contain up to 96 letters, digits, dots, underscores or hyphens.";
    }
    {
      assertion = t.ipv6Prefix != null;
      message = "Select an idr.mesh.etcd cluster for template ${name}.";
    }
    {
      assertion = lib.all (id: builtins.match common.serviceIdPattern id != null && t.peers.${id}.psk != null) (lib.attrNames t.peers);
      message = "Each peer in idr.mesh.templates.${name} needs a 12-digit lowercase hexadecimal ID and a PSK.";
    }
    {
      assertion = lib.allUnique names && lib.all (n: !lib.hasSuffix ".mesh" n && lib.stringLength n <= 253) names;
      message = "Mesh aliases in template ${name} must be distinct DNS names outside .mesh.";
    }
    {
      assertion = lib.all (entry: lib.isInt entry.port || entry.port.from <= entry.port.to) (lib.concatMap (p: p.activeInbound) members);
      message = "Invalid inbound port range in mesh template ${name}.";
    }
  ];
  targets = lib.unique (lib.concatMap (t: t.pskTargets) (lib.attrValues templates));
  settings = lib.mapAttrs' (name: t: lib.nameValuePair "idr-mesh/settings/${name}.json" {source = t.settingsFile;}) templateProfiles;
  refresh = "${setupExe} ctl refresh-attachments";
  trust = lib.filterAttrs (_: granted: granted != {}) (lib.mapAttrs (_: trustOf) templates);
  static = lib.filterAttrs (name: _: config.systemd.services.${name}.enable) meshServices;
  available = cfg.portRange.to - cfg.portRange.from - lib.length (lib.attrNames static);
in {
  options.idr.mesh.attachmentCapacity = mkOption {
    type = types.ints.unsigned;
    internal = true;
    readOnly = true;
    default = lib.max 0 available;
    defaultText = lib.literalMD "WireGuard ports left after ordinary local workloads";
    description = "Maximum concurrent runtime attachments across all pools, including any overlap during replacement.";
  };
  options.idr.mesh.attachmentReservations = mkOption {
    type = types.attrsOf types.ints.unsigned;
    internal = true;
    default = {};
    description = "Concurrent attachment slots that runtimes reserve, keyed by local pool. Include rollout overlap.";
  };
  options.idr.mesh.templates = mkOption {
    type = types.attrsOf (types.submodule template);
    default = {};
    description = "Mesh policies for instances that a trusted caller attaches to existing network namespaces.";
  };
  config = lib.mkMerge [
    {
      assertions = [
        {
          assertion = cfg.enable || cfg.templates == {};
          message = "Mesh templates require idr.mesh.enable.";
        }
      ];
    }
    (lib.mkIf cfg.enable {
      assertions =
        [
          {
            assertion = templates == {} || (available > 0 && lib.foldl' builtins.add 0 (lib.attrValues cfg.attachmentReservations) <= available);
            message = "Mesh attachments and ordinary workloads exceed idr.mesh.portRange. Reserve a port per instance and one for health checks.";
          }
          {
            assertion = templates == {} || config.idr.network.enable;
            message = "Mesh attachments need idr.network.enable to identify the root network namespace.";
          }
          {
            assertion = lib.all (n: !(templateProfiles ? ${n}) && builtins.match "idr-attached-[0-9a-f]{64}-[A-Za-z0-9][A-Za-z0-9_.-]{0,95}" n == null) (lib.attrNames meshServices);
            message = "A mesh service name conflicts with a declared template profile or the reserved runtime attachment name.";
          }
        ]
        ++ lib.concatLists (lib.mapAttrsToList validate templates);
      environment.etc = settings;
      idr.secrets-used = lib.concatMap (t: lib.filter (s: s != null) (lib.mapAttrsToList (_: p: p.psk) t.peers)) (lib.attrValues templates);
      idr.secrets-restarts =
        map (target: {
          inherit target;
          service = "idr-mesh-attachments";
        })
        targets;
      # The agent watches the first one from boot.
      systemd.tmpfiles.rules = [
        "d /run/idr-mesh-attachments 0755 root root -"
        "d /run/idr-mesh-attachments/views 0700 root root -"
        "d /run/idr-mesh-attachments/trust 0700 root root -"
      ];
      # This unit has no policy or secret triggers. Keep attachments on a
      # reload or daemon restart, but fence them before the last template
      # and the privileged socket leave the machine.
      systemd.services.idr-mesh-attachments-owner = lib.mkIf (templates != {}) {
        description = "Hold the local mesh attachments";
        wantedBy = ["multi-user.target"];
        # Wanted, not required: a restart of the socket must not detach them,
        # nor wait for a stop that itself waits for netd.
        wants = ["idr-mesh-netd.socket"];
        after = ["idr-mesh-netd.socket"];
        restartIfChanged = false;
        # When the last template and netd leave together, detach-all
        # removes the links, rules and namespace pins itself.
        serviceConfig = top.idr-lib.hardening.namespaceManager {
          CapabilityBoundingSet = ["CAP_DAC_OVERRIDE" "CAP_NET_ADMIN" "CAP_SYS_ADMIN"];
          Type = "oneshot";
          RemainAfterExit = true;
          ExecStop = "${setupExe} ctl detach-all";
          TimeoutStopSec = "15min";
        };
      };
      systemd.services.idr-mesh-attachments = lib.mkIf (templates != {}) {
        description = "Reconcile attached mesh namespaces";
        wantedBy = ["multi-user.target"];
        wants = ["idr-mesh-netd.socket"] ++ targets;
        after = ["idr-mesh-netd.socket" "idr-mesh-attachments-owner.service"] ++ targets;
        restartTriggers =
          lib.concatLists (lib.mapAttrsToList (name: service: [service.settingsFile config.environment.etc."idr-mesh/firewall/${name}.json".source]) templateProfiles)
          ++ [(builtins.toJSON trust)]
          # A VM that uses its host's certificates has no such file.
          ++ lib.optional (trust != {} && config.environment.etc ? "ssl/certs/ca-certificates.crt") config.environment.etc."ssl/certs/ca-certificates.crt".source;
        serviceConfig = top.idr-lib.hardening.local {
          DynamicUser = false;
          Type = "oneshot";
          ExecStart = refresh;
          RemainAfterExit = true;
          TimeoutStartSec = "15min";
          # The failed start still fails the deployment.
          Restart = "on-failure";
          RestartSec = "30s";
          RestartSteps = 5;
          RestartMaxDelaySec = "10min";
        };
      };
    })
  ];
}
