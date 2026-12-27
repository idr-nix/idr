# The external processor shared by the HTTP attachments of one gateway.
top: {
  config,
  lib,
  options,
  systemdPackage,
  ...
}: let
  inherit (lib) mkOption types;
  cfg = config.idr.coraza;
  inherit (systemdPackage.stdenv.hostPlatform) system;
  pkgs = top.inputs.nixpkgs.legacyPackages.${system};
  processor = lib.getExe top.self.packages.${system}.idr-coraza;
  engine = builtins.hashString "sha256" processor;
  unit = config.systemd.unitName or (baseNameOf (dirOf config.configData.generation.path));
  enabled = cfg.policies != {};
  mesh = config.idr.mesh.enable;

  # A Unix socket path has at most 107 bytes even when the service's unit
  # name is much longer.
  state =
    "idr-coraza-"
    + (
      if lib.stringLength unit <= 70
      then unit
      else "sha256-${builtins.hashString "sha256" unit}"
    );
  registry = "/var/lib/${state}";
  control = "/run/${state}/control";
  companion = "${unit}-coraza.service";
  systemctl = lib.getExe' systemdPackage "systemctl";
  serve = "${processor} serve --listen 127.0.0.1:${toString cfg.port} --registry ${registry} --engine ${engine} --control ${control}";

  # Identical immutable revisions from different attachments share one entry.
  # A disagreement about the contents of a revision is a configuration error.
  revision = types.mkOptionType {
    name = "Coraza revision";
    description = "Coraza policy or caller group";
    check = lib.isAttrs;
    merge = lib.mergeEqualOption;
  };
  manifest = pkgs.writeTextFile {
    name = "idr-coraza-policies.json";
    text = builtins.toJSON {
      inherit (cfg) callerGroups;
      policies = lib.mapAttrs (_: p: builtins.removeAttrs p ["failureMode"]) cfg.policies;
    };
    checkPhase = lib.optionalString (pkgs.stdenv.buildPlatform.canExecute pkgs.stdenv.hostPlatform) ''
      ${processor} check "$target"
    '';
  };
in {
  _class = "service";
  key = toString ./service-module.nix;
  imports = [(lib.modules.importApply ../mesh/service-module.nix top) top.self.modules.service.telemetry];

  options.idr.coraza = {
    port = mkOption {
      type = types.ints.between 1 65535;
      default = 1023;
      description = "Loopback TCP port of this gateway's Coraza processor in its network namespace.";
    };
    policies = mkOption {
      internal = true;
      type = types.attrsOf revision;
      default = {};
      description = "Policies attached to this gateway, keyed by the SHA-256 of their settings.";
    };
    callerGroups = mkOption {
      internal = true;
      type = types.attrsOf revision;
      default = {};
      description = "Gateway-selected groups of mesh caller ranges and policy revisions.";
    };
    loader = mkOption {
      internal = true;
      readOnly = true;
      type = types.pathInStore;
      description = "Command in the gateway's pinned generation that makes its policies available before applying its configuration.";
    };
  };

  config = {
    idr.coraza.loader =
      if !enabled
      then
        pkgs.writeShellScript "idr-coraza-inactive" ''
          set -eu
          # NixOS keeps a removed companion up while the old gateway drains.
          # After daemon-reload its unit file is gone along with the
          # StopWhenUnneeded setting. A fresh, unprotected gateway can now
          # release it. A newer deployment may already have restored the unit.
          if [[ "$1" = start && -S ${lib.escapeShellArg control} ]]; then
            if [[ "$(${systemctl} show --value --property=LoadState ${lib.escapeShellArg companion})" = not-found ]] &&
              ${systemctl} is-active --quiet ${lib.escapeShellArg companion}; then
              ${systemctl} --no-block --job-mode=fail stop ${lib.escapeShellArg companion}
            fi
          fi
        ''
      else
        pkgs.writeShellScript "idr-coraza-load" ''
          set -eu
          if [[ "$1" = applied ]]; then
            exec ${processor} "$@" --control ${lib.escapeShellArg control}
          fi
          companion=${lib.escapeShellArg companion}
          process="/proc/$(${systemctl} show --value --property=MainPID "$companion")"
          arguments=$(${lib.getExe' pkgs.coreutils "tr"} '\0' ' ' < "$process/cmdline") || arguments=
          # Only the processor itself sees its credentials.
          if [[ "$arguments" != ${lib.escapeShellArg "${serve} "} ]] ||
            ! ${lib.getExe' pkgs.diffutils "cmp"} --silent "$process/root/run/credentials/$companion/unit" "/etc/systemd/system/$companion"; then
            ${systemctl} restart "$companion"
          fi
          case "$1" in
            # A fresh gateway has no connections using its previous policies.
            start)  set -- --replace ;;
            reload) set -- ;;
            *) exit 2 ;;
          esac
          exec ${processor} load "$@" --control ${lib.escapeShellArg control} ${manifest}
        '';

    # The unit does not restart when the processor dies.
    idr.telemetry.alerts = lib.mkIf enabled {
      idr-coraza = {
        language = "logql";
        rules.IdrCorazaProcessorDied = lib.mapAttrsRecursive (_: lib.mkDefault) {
          expr = ''sum by (machine, source) (count_over_time({source="${unit}"} |= `"msg":"Coraza processor died"` [10m])) > 0'';
          annotations.summary = "The Coraza processor of {{ $labels.source }} on {{ $labels.machine }} died and was replaced, {{ $value }} times in ten minutes. Requests that it was inspecting failed or passed uninspected. The journal of ${unit}-coraza.service tells why.";
        };
      };
    };

    # The loader replaces a processor whose unit changed.
    systemd.${
      if options ? systemd.reloadsFor
      then "reloadsFor"
      else null
    } =
      lib.optional enabled "coraza";
    idr.mesh.units = lib.optional (enabled && mesh) "coraza";
    idr.network.units = lib.optional (enabled && !mesh) "coraza";
    systemd.service.wants = lib.optional (enabled && !mesh) companion;
    systemd.service.after = lib.optional enabled companion;

    systemd.services = lib.optionalAttrs enabled {
      coraza = {
        description = "Coraza HTTP processor for ${unit}";
        unitConfig.StopWhenUnneeded = lib.mkIf (!mesh) true;
        # The gateway releases the removed unit after draining.
        unitConfig.X-StopOnRemoval = false;
        # The earlier processor serves while a new one fails to start, until
        # systemd gives up.
        unitConfig.StartLimitIntervalSec = 0;
        # The gateway's loader restarts it, before a reload or start that needs
        # the new definition. The gateway's requests then wait or go on: systemd
        # keeps the sockets, and the earlier process finishes its streams.
        restartIfChanged = false;
        serviceConfig = {
          KillMode = "process";
          NotifyAccess = "all";
          # The current address, earlier ones and the pipe between processes.
          # The next processor cannot start beside one whose address did not fit.
          FileDescriptorStoreMax = 16;
          # The main process starts another processor.
          OOMPolicy = "continue";
          Type = "notify";
          DynamicUser = true;
          StateDirectory = state;
          StateDirectoryMode = "0700";
          # A gateway's mount namespace hides other dynamic users' private
          # state. Its privileged loader can connect to this runtime socket.
          RuntimeDirectory = state;
          RuntimeDirectoryMode = "0700";
          UMask = "0077";
          PrivateTmp = true;
          AmbientCapabilities = lib.optional (cfg.port < 1024) "CAP_NET_BIND_SERVICE";
          CapabilityBoundingSet = lib.optional (cfg.port < 1024) "CAP_NET_BIND_SERVICE";
          ExecStart = serve;
          # The definition that this process started with, for the loader.
          LoadCredential = ["unit:/etc/systemd/system/${companion}"];
          Restart = "on-failure";
          RestartSec = "1s";
        };
      };
    };
  };
}
