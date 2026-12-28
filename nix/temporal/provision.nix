top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkIf mkOption types;
  inherit (config.idr) mesh telemetry temporal;
  inherit (temporal) provision replicas;
  inherit (systemdPackage.stdenv.hostPlatform) system;
  pkgs = top.inputs.nixpkgs.legacyPackages.${system};
  program = lib.getExe top.self.packages.${system}.idr-temporal-provision;
  unit = config.systemd.unitName;
  name = "temporal-provision";
  runtime = "${name}-${unit}";
  metrics = "/run/${runtime}/metrics.prom";
  own = ''source=${builtins.toJSON unit},endpoint="files"'';
  eligible = lib.elem "internal-frontend" temporal.services;
  active = provision.namespaces != {};
  rpc = temporal.settings.services.internal-frontend.rpc;
  tls = temporal.settings.global.tls.internode or {};
  server = tls.server or {};
  client = tls.client or {};
  secure = (server.keyFile or "") != "" || (server.keyData or "") != "";
  mutual = secure && (server.requireClientAuth or false);
  roots = client.rootCaFiles or [];
  cert = server.certFile or "";
  key = server.keyFile or "";
  path = f:
    if top.idr-lib.isSecret f
    then f.path
    else f;
  secrets = lib.filter top.idr-lib.isSecret (lib.optionals secure roots ++ lib.optionals mutual [cert key]);
  targets = lib.unique (map (secret: secret.restartTarget) secrets);
  host =
    if (rpc.bindOnIP or "::") == "::"
    then "::1"
    else if lib.elem rpc.bindOnIP ["" "0.0.0.0"]
    then "127.0.0.1"
    else rpc.bindOnIP;
  desired = pkgs.writeText "temporal-namespaces.json" (builtins.toJSON provision.namespaces);
  declaration =
    if active && pkgs.stdenv.buildPlatform.canExecute pkgs.stdenv.hostPlatform
    then
      pkgs.runCommand "temporal-declaration.json" {} ''
        ${program} --check ${desired}
        cp ${desired} "$out"
      ''
    else desired;
  controller = pkgs.writeText "temporal-provision.json" (builtins.toJSON {
    inherit declaration host;
    port = rpc.grpcPort;
    tls =
      if !secure
      then null
      else
        {
          serverName = client.serverName or "";
          rootCaFiles = map path roots;
        }
        // lib.optionalAttrs mutual {
          certFile = path cert;
          keyFile = path key;
        };
    inherit (provision) interval;
    metrics =
      if telemetry.collecting
      then metrics
      else null;
    check = lib.optionals replicas.enable mesh.declarations.${name}.check;
    lease =
      if replicas.enable
      then "/run/idr-mesh/leases/${name}.json"
      else null;
  });
  optional = description:
    mkOption {
      inherit description;
      type = types.nullOr types.nonEmptyStr;
      default = null;
    };
in {
  _class = "service";
  key = toString ./provision.nix;

  options.idr.temporal.provision = {
    namespaces = mkOption {
      default = {};
      description = "Namespaces to reconcile through the local internal frontend. Removing a declaration leaves the namespace, its workflows and search attributes intact.";
      type = types.attrsOf (types.submodule {
        options = {
          retention = optional "Workflow history retention as a Temporal duration, for example 72h or 3d. Required to create a namespace. Omit to keep an existing retention period. IDR refuses reductions.";
          ownerEmail = optional "Owner email to set on the namespace.";
          description = optional "Description to set on the namespace.";
          data = mkOption {
            type = types.attrsOf types.str;
            default = {};
            description = "Namespace metadata to set. Other keys are preserved.";
          };
          searchAttributes = mkOption {
            type = types.attrsOf (types.enum ["Text" "Keyword" "Int" "Double" "Bool" "Datetime" "KeywordList"]);
            default = {};
            description = "Custom search attributes by alias. IDR adds missing names and reports incompatible types.";
          };
        };
      });
    };
    interval = mkOption {
      type = types.ints.positive;
      default = 300;
      description = "Seconds between checks for namespace drift. Failed checks retry with backoff up to this interval.";
    };
  };

  config = lib.mkMerge [
    # Publish withdrawals too. A history-only replica must not withdraw
    # the declarations of the internal frontends when it joins.
    (mkIf (replicas.enable && eligible) {
      idr.mesh.declarations.${name} = {
        file = declaration;
        lease =
          if active
          then name
          else null;
      };
    })
    (mkIf active {
      assertions = [
        {
          assertion = eligible;
          message = "Include internal-frontend in idr.temporal.services on ${unit} to provision namespaces.";
        }
        {
          assertion = !secure || ((client.rootCaData or []) == [] && !(client.disableHostVerification or false) && (!mutual || (cert != "" && key != "")));
          message = "For Temporal ${unit} provisioning with internode TLS, use rootCaFiles and host verification. For mutual TLS set both certFile and keyFile.";
        }
      ];
      idr.secrets-used = secrets;
      idr.secrets-restarts-units.provision = targets;
      idr.mesh.units = lib.optional mesh.enable "provision";
      idr.network.units = lib.optional (!mesh.enable) "provision";
      systemd.services.provision = {
        description = "Reconcile Temporal ${unit} namespaces and search attributes";
        wantedBy = lib.optional (!mesh.enable) "${unit}.service";
        wants = targets;
        after = ["${unit}.service"] ++ targets;
        partOf = ["${unit}.service"];
        serviceConfig = {
          DynamicUser = true;
          SupplementaryGroups = lib.unique (map (secret: secret.group) secrets);
          RuntimeDirectory = runtime;
          ExecStart = "${program} ${controller}";
          Restart = "on-failure";
          RestartSec = 5;
        };
      };
      idr.telemetry = mkIf telemetry.collecting {
        metrics.temporal-provision = {
          format = "prometheus";
          file = metrics;
        };
        alerts.idr-temporal.rules = lib.mapAttrsRecursive (_: lib.mkDefault) {
          IdrTemporalProvisionFailed = {
            expr = "idr_temporal_provision_failed{${own}} == 1";
            for = "2m";
            annotations.summary = "Temporal {{ $labels.source }} cannot apply its namespace declarations on {{ $labels.machine }}.";
          };
          IdrTemporalProvisionSlow = {
            expr = "idr_temporal_provision_duration_seconds{${own}} > 30 or rate(idr_temporal_provision_cpu_seconds_total{${own}}[15m]) > 0.2";
            annotations.summary = "Temporal {{ $labels.source }} takes over 30 seconds or a fifth of a CPU to provision on {{ $labels.machine }}.";
          };
        };
      };
    })
  ];
}
