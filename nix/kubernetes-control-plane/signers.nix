top: servers: {
  config,
  lib,
  options,
  pkgs,
  ...
}: let
  controllers = top.idr-lib.concatMapServices (unit: service: let
    signers = service.idr.kube-controller-manager.signers or null;
    api = lib.findFirst (server: server.unit == (service.idr.network.join or null)) null servers;
  in
    lib.optional (signers != null && api != null && api.nodeAuthorities != null) {
      inherit unit api signers;
    })
  config.system.services;
  watch = {
    unit,
    api,
    signers,
  }: let
    name = "${unit}-signer";
    enable = config.systemd.services.${unit}.enable;
    writer = "${api.unit}-authorities";
    state = "/run/${writer}/state.json";
    directory = "/run/${name}";
    paths = pkgs.writers.writeJSON "signers-${unit}.json" {
      inherit directory;
      state = "/run/worker-trust/state.json";
      unit = "${unit}.service";
      signers = lib.mapAttrs (_: s: "${s.caCert}") (lib.filterAttrs (_: s: s != null) signers);
      bundles = {inherit (api.nodeAuthorities) client serving;};
    };
    checked = pkgs.runCommand "checked-signers-${unit}.json" {} ''
      ${lib.getExe pkgs.buildPackages.nushell} -n ${./signer.nu} check ${paths} "$out"
    '';
    program = pkgs.writers.writeNu "check-${name}" {
      makeWrapperArgs = ["--prefix" "PATH" ":" (lib.makeBinPath [config.systemd.package])];
    } (builtins.readFile ./signer.nu);
    helper = top.idr-lib.hardening.service {
      Type = "oneshot";
      DynamicUser = false;
      PrivateNetwork = true;
      RestrictAddressFamilies = ["AF_UNIX"];
    };
  in
    {
      systemd.services.${unit} = {
        after = ["${writer}.service"];
        wants = ["${writer}.service"];
        serviceConfig.BindReadOnlyPaths = ["-/run/${writer}:/run/worker-trust"];
        serviceConfig.ExecCondition = lib.mkBefore ["${program} condition ${checked}"];
      };
      systemd.services.${name} = {
        inherit enable;
        description = "Hold ${unit} while the API no longer trusts its worker signer";
        wantedBy = ["multi-user.target"];
        after = ["${writer}.service"];
        serviceConfig =
          helper
          // {
            RuntimeDirectory = name;
            BindReadOnlyPaths = ["-/run/${writer}:/run/worker-trust"];
            RuntimeDirectoryPreserve = true;
            UMask = "0022";
            ExecStart = "${program} reconcile ${checked}";
            Restart = "on-failure";
            RestartSec = "5s";
          };
      };
      # Observe changes made during a reconciliation as well.
      systemd.paths."${name}-again" = {
        inherit enable;
        wantedBy = ["paths.target"];
        pathConfig.PathChanged = state;
      };
      systemd.services."${name}-again" = {
        inherit enable;
        after = ["${name}.service"];
        serviceConfig =
          helper
          // {
            ExecStart = "${config.systemd.package}/bin/systemctl --no-block start ${name}.service";
          };
      };
    }
    // lib.optionalAttrs (options.idr ? telemetry.sources) {
      idr.telemetry.sources.${name} = {
        units = ["${name}.service" "${name}-again.service"];
        metrics.signer = {
          format = "prometheus";
          file = "${directory}/metrics.prom";
        };
        alerts.kubernetes-signer.rules.IdrKubernetesSignerHeld = lib.mapAttrsRecursive (_: lib.mkDefault) {
          expr = ''idr_kubernetes_signer_held{source="${name}"} == 1'';
          for = "15m";
          annotations.summary = "${unit} on {{ $labels.machine }} has stopped signing because its API server follows different worker authorities.";
        };
      };
    };
in {
  config = let
    watchers = map watch controllers;
  in
    {
      systemd.services = lib.mkMerge (map (w: w.systemd.services) watchers);
      systemd.paths = lib.mkMerge (map (w: w.systemd.paths) watchers);
    }
    // lib.optionalAttrs (options.idr ? telemetry.sources) {
      idr.telemetry.sources = lib.mkMerge (map (w: w.idr.telemetry.sources) watchers);
    };
}
