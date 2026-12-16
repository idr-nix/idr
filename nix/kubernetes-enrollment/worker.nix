top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkOption types;
  k = top.idr-lib.kubernetes;
  system = systemdPackage.stdenv.hostPlatform.system;
  pkgs = top.inputs.nixpkgs.legacyPackages.${system};
  program = lib.getExe top.self.packages.${system}.idr-kubernetes-enrollment;
  cfg = config.idr.kubernetes-enrollment;
  mesh = config.idr.mesh;
  unit = config.systemd.unitName;
  state = "/var/lib/idr-kubernetes-node/${unit}/enrollment";
  endpoint = api: {
    inherit (api) server tlsServerName;
    caFile = "${api.caFile}";
  };
  inherit (cfg) kubeletGroup;
  runtime = "/run/${unit}-enrollment";
  metrics = "${runtime}/metrics.prom";
  own = ''source="${unit}"'';
  registrarId = builtins.match "https://([a-f0-9]{12})\\.mesh(:[0-9]+)?" cfg.registrar.server;
  alerts = {
    # Give renewal a few retries from its due time. The one-hour tokens
    # then still have about 18 minutes left.
    IdrKubernetesWorkerCredentialExpiring = {
      expr = "idr_kubernetes_enrollment_credential_expiry_seconds{${own}} - time() < (idr_kubernetes_enrollment_credential_expiry_seconds{${own}} - idr_kubernetes_enrollment_credential_start_seconds{${own}}) / 3";
      for = "2m";
      annotations.summary = "Worker {{ $labels.source }} on {{ $labels.machine }} has {{ $value | humanizeDuration }} left to renew its {{ $labels.credential }}. Check the enrollment journal.";
    };
  };
  common = {
    inherit state kubeletGroup;
    inherit (cfg) identityFile cluster agent;
    transport =
      if cfg.transport == "physical"
      then "physical"
      else if cfg.ipv4
      then "mesh-dual"
      else "mesh-ipv6";
    inherit (mesh) id;
    api = endpoint cfg.api;
    registrar = endpoint cfg.registrar;
  };
  settings = pkgs.writeText "enrollment-${unit}.json" (builtins.toJSON common);
  # Only the renewal reads these. A deployment of new bundles restarts it
  # and leaves the worker that runs prepare alone.
  renewal = pkgs.writeText "enrollment-renewal-${unit}.json" (builtins.toJSON (common
    // {
      inherit metrics;
      servingIssuers =
        if cfg.servingIssuers == null
        then ""
        else "${cfg.servingIssuers}";
    }));
  command = action: [program action (toString settings)];
  renew = action: [program action (toString renewal)];
  file = path: {
    path = "${state}/${path}";
    group = "root";
  };
  kubeletFile = path: {
    path = "${state}/${path}";
    group =
      if kubeletGroup == null
      then "root"
      else kubeletGroup;
  };
  output = type: description:
    mkOption {
      inherit type description;
      readOnly = true;
    };
  argv = types.listOf types.str;
in {
  _class = "service";
  key = toString ./worker.nix;
  imports = [top.self.modules.service.telemetry];
  options.idr.kubernetes-enrollment = {
    inherit ((import ./common.nix {inherit top lib cfg systemdPackage;}).options) cluster;
    registrar = mkOption {
      type = k.types.api;
      description = "Registrar mesh HTTPS endpoint and public trust bundle.";
    };
    api = mkOption {
      type = k.types.api;
      description = "Direct Kubernetes API endpoint and public trust bundle in the management mesh.";
    };
    servingIssuers = mkOption {
      type = types.nullOr types.path;
      description = "Public PEM bundle of the authorities that the cluster deploys for kubelet HTTPS certificates. The worker requests a new certificate when the authority of its own is not among them.";
    };
    identityFile = mkOption {
      type = types.externalPath;
      description = "Private v1 identity published by the worker parent after preparation.";
    };
    transport = mkOption {
      type = types.enum ["physical" "mesh"];
      description = "Transport carrying Pod traffic.";
    };
    ipv4 = mkOption {
      type = types.bool;
      default = true;
      description = "Expect IPv4 on the worker, alongside mesh IPv6 or alone on a physical fabric. Set false for IPv6-only mesh workers.";
    };
    agent = mkOption {
      type = types.bool;
      default = true;
      description = "Request and renew a dedicated Cilium agent credential after Node registration.";
    };
    prepare = output argv "Command returning the assigned worker identity in the management namespace. Append --physical-ip and the measured address on a physical worker.";
    agentReady = output argv "Local check for a provisioned agent token.";
    bootstrapToken = output top.idr-lib.types.secret "Kubelet bootstrap bearer token file.";
    agentToken = output top.idr-lib.types.secret "Node-bound token in a dedicated directory for the Cilium agent.";
    serving = output k.types.leaf "DNS-only serving certificate and key for kubelet.";
    kubeletGroup = mkOption {
      type = types.nullOr types.nonEmptyStr;
      default = null;
      internal = true;
      description = "Group through which a worker gives its kubelet access to the bootstrap token and serving pair.";
    };
    bindingFile = output types.str "Persistent drain binding available after Node registration.";
    signDrain = output argv "Sign a drain challenge on standard input with the worker key.";
  };
  config = {
    assertions = [
      {
        assertion = cfg.servingIssuers != null;
        message = "Enrollment needs servingIssuers, the bundle of the authorities that the cluster deploys for kubelet HTTPS certificates.";
      }
      {
        assertion = cfg.transport == "mesh" || cfg.ipv4;
        message = "Physical worker enrollment requires IPv4.";
      }
      {
        assertion = mesh.enable && mesh.instanceName != null && (!lib.isString mesh.instanceName || builtins.stringLength mesh.instanceName <= 45);
        message = "Enrollment needs a named mesh instance fitting the 63 character Kubernetes hostname label with its mesh suffix.";
      }
      {
        assertion = lib.all (api: k.apiSecrets api == []) [cfg.registrar cfg.api] && registrarId != null;
        message = "Enrollment requires a direct registrar service URL on the mesh and public endpoints without supplied API credentials.";
      }
      {
        assertion = registrarId == null || (mesh.peers ? ${lib.head registrarId} && !mesh.peers.${lib.head registrarId}.link);
        message = "Enrollment needs a direct mesh peer for the service ID in registrar.server.";
      }
    ];
    idr.kubernetes-enrollment = {
      prepare = command "prepare";
      signDrain = command "sign";
      bindingFile = "${state}/binding.json";
      agentReady = ["${pkgs.coreutils}/bin/test" "-s" cfg.agentToken.path];
      bootstrapToken = kubeletFile "bootstrap/token";
      agentToken = file "agent/token";
      serving = {
        cert = kubeletFile "serving/pair.pem";
        certKey = kubeletFile "serving/pair.pem";
      };
    };
    idr.secrets-used = [cfg.bootstrapToken] ++ k.leafSecrets cfg.serving ++ lib.optional cfg.agent cfg.agentToken;
    idr.mesh.units = ["enrollment"];
    idr.mesh.dependencies = k.meshPeers [cfg.registrar.server cfg.api.server];
    idr.telemetry = {
      metrics.enrollment = {
        format = "prometheus";
        file = metrics;
      };
      alerts.idr-kubernetes-enrollment.rules = lib.mapAttrsRecursive (_: lib.mkDefault) alerts;
    };
    systemd.services.enrollment = {
      description = "Renew worker credentials for ${unit}";
      after = ["${unit}.service"];
      unitConfig.StartLimitIntervalSec = 0;
      serviceConfig = let
        helper = import ../kubernetes-node/root-helper.nix top;
      in
        helper
        // lib.optionalAttrs (kubeletGroup != null) {
          # Kubelet's files belong to a group of this process.
          SupplementaryGroups = [kubeletGroup];
          SystemCallFilter = helper.SystemCallFilter ++ ["@chown"];
        }
        // {
          ExecStart = lib.escapeShellArgs (renew "renew");
          ExecReload = [
            (lib.escapeShellArgs (renew "rotate"))
            "${pkgs.coreutils}/bin/kill -HUP $MAINPID"
          ];
          TimeoutStartSec = "3min";
          Restart = "always";
          RestartSec = "5s";
          ReadWritePaths = ["-/var/lib/idr-kubernetes-node/${unit}"];
          # The last expiry dates stay visible while the service fails.
          RuntimeDirectory = lib.removePrefix "/run/" runtime;
          RuntimeDirectoryPreserve = true;
        };
    };
  };
}
