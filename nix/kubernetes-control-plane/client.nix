{
  cfg,
  lib,
  idr-lib,
  k,
  pkgs,
  manager,
  argumentsFor,
  name,
  unit,
  systemdPackage,
  network,
  versions,
}: let
  inherit (lib) mkOption types;
  kubeconfig = toString (k.kubeconfigFile pkgs cfg.api);
  signing = k.controller cfg.signers;
  settings = cfg.settings;
  # A leader exits once it could not renew its lease for the length of the
  # deadline, so the deadline outlasts a restart of its API server.
  leaseDuration = "25s";
  renewDeadline = "20s";
  config = path:
    lib.recursiveUpdate {leaderElection = {inherit leaseDuration renewDeadline;};} (lib.recursiveUpdate settings {
      apiVersion = "kubescheduler.config.k8s.io/v1";
      kind = "KubeSchedulerConfiguration";
      clientConnection.kubeconfig = path;
    });
  files = idr-lib.secretSettings {
    inherit pkgs;
    settings = config kubeconfig;
    name = "scheduler";
  };
  scheduler = path: pkgs.writers.writeJSON "scheduler.json" (idr-lib.mapSettingsSecrets (s: s.path) (config path));
  validationFlags = lib.filterAttrs (key: _:
    lib.elem key ["feature-gates" "emulated-version" "min-compatibility-version"]
    || lib.hasPrefix "leader-elect" key)
  cfg.flags;
  validationCommand = lib.concatStringsSep " " (
    ["${cfg.package}/bin/kube-scheduler"] ++ map lib.escapeShellArg (argumentsFor validationFlags)
  );
  # After a change of its minor version the client waits for its API servers
  # to reach that version, as in a live switch before its API server's turn.
  authority = builtins.match "https://(\\[([^]]+)]|([^]/:[]+))(:([0-9]+))?(/.*)?" cfg.api.server;
  part = builtins.elemAt authority;
  directory = "/run/${unit}-version";
  passed = "${directory}/passed";
  selected = "${directory}/selected";
  metrics = "${directory}/metrics.prom";
  gate = pkgs.writers.writeNu "kubernetes-control-plane-version" {
    makeWrapperArgs = ["--prefix" "PATH" ":" (lib.makeBinPath [pkgs.curl pkgs.getent systemdPackage])];
  } (builtins.readFile ../kubernetes-node/version.nu);
  gateSettings = pkgs.writeText "${unit}-version.json" (builtins.toJSON {
    emulateFrom = (versions.oldest cfg).minor;
    host =
      if part 1 != null
      then part 1
      else part 2;
    server =
      if cfg.api.tlsServerName != null
      then cfg.api.tlsServerName
      else part 0;
    port =
      if part 4 == null
      then 443
      else lib.toInt (part 4);
    path = lib.removeSuffix "/" (lib.defaultTo "" (part 5));
    caFile = "${cfg.api.caFile}";
    held =
      versions.effective cfg
      // {
        inherit name unit;
      };
    metric = "idr_kubernetes_control_plane_version";
    perVersion = true;
    client =
      lib.mapNullable (client: {
        cert = toString client.cert.path;
        key = toString client.certKey.path;
      })
      cfg.api.client;
    token = lib.mapNullable (token: toString token.path) cfg.api.tokenFile;
    inherit metrics passed;
    started = "${directory}/started";
    holds = "${directory}/holds";
  });
  signingDuration = "2160h";
  # Kubelets use the certificates of a replaced authority until they end.
  issuing = map (key:
    k.issuing {
      what = "${name} of ${unit}";
      inherit key;
      lifetime = k.seconds (lib.last (lib.toList (cfg.flags.cluster-signing-duration or signingDuration)));
      setting = "flags.cluster-signing-duration";
    }) (lib.optionals manager signing.secrets);
in {
  inherit selected;
  # The scheduler constructs extenders (including TLS clients) before
  # writing its completed configuration. Their files may exist only at run time.
  check = lib.optionalString (!manager && !(settings ? extenders)) ''
    ${validationCommand} --config=${scheduler ""} --secure-port=0 \
      --master=https://127.0.0.1 --write-config-to=validated.yaml
  '';
  options =
    {
      api = mkOption {
        type = k.types.api;
        description = "Authenticated management API connection for this component, also used for delegated authentication and authorization.";
      };
    }
    // (
      if manager
      then {
        signers = mkOption {
          type = types.nullOr k.types.signers;
          default = null;
          description = "Dedicated kubelet client and optional serving signers. Null keeps CA keys outside the controller manager.";
        };
      }
      else {
        settings = mkOption {
          type =
            types.attrsOf
            (idr-lib.types.jsonMergedBy {
              key = _: null;
              atomTypes = [idr-lib.types.settingsSecret];
            }).json;
          default = {};
          description = "KubeSchedulerConfiguration v1 fields. A secret supplies its path. The module supplies the kind, version and clientConnection.kubeconfig.";
        };
      }
    );

  defaults =
    if manager
    then {
      leader-elect = true;
      leader-elect-lease-duration = leaseDuration;
      leader-elect-renew-deadline = renewDeadline;
      cluster-signing-duration = signingDuration;
      use-service-account-credentials = true;
      root-ca-file = "${cfg.api.caFile}";
      flex-volume-plugin-dir = "${pkgs.emptyDirectory}";
    }
    else {
      # The API can disappear between /readyz and the scheduler's lookup.
      # A scheduler that skips it never installs request-header authentication.
      authentication-tolerate-lookup-failure = false;
    };
  flags =
    {
      authentication-kubeconfig = kubeconfig;
      authorization-kubeconfig = kubeconfig;
    }
    // (
      if manager
      then signing.flags // {inherit kubeconfig;}
      else {config = toString (scheduler kubeconfig);}
    );
  reserved = key:
    lib.elem key ["master" "kubeconfig" "write-config-to"]
    || (manager && lib.hasPrefix "cluster-signing-" key && key != "cluster-signing-duration");
  live = k.apiSecrets cfg.api ++ lib.optionals manager signing.secrets;
  restart = lib.optionals (!manager) files.secrets;
  assertions =
    [
      {
        assertion = k.apiSecrets cfg.api != [];
        message = "The Kubernetes controller manager and scheduler each need their own authenticated API connection.";
      }
      {
        assertion = manager || !(settings ? kind || settings ? apiVersion || settings ? clientConnection.kubeconfig);
        message = "The scheduler supplies kind, apiVersion and clientConnection.kubeconfig from its API connection.";
      }
      {
        assertion = authority != null;
        message = "The API URL of ${name} needs a host name or an address, and an optional numeric port.";
      }
    ]
    ++ lib.concatMap (i: i.assertions) issuing;
  config = lib.mkMerge [
    (lib.optionalAttrs network {idr.network.units = ["version"];})
    {idr.secrets-issuer-retention = lib.concatMap (i: i.retention) issuing;}
    {
      systemd.service = {
        wants = ["${unit}-version.service"];
        serviceConfig = {
          # Skipped, not failed, so that a switch while it waits succeeds.
          ExecCondition = ["+${gate} condition ${gateSettings}"];
          # The root-owned gate is private and may move again during the
          # readiness wait. Give this invocation its own readable selection.
          ExecStartPre =
            lib.optional (versions.oldest cfg != versions.effective cfg)
            "+${pkgs.coreutils}/bin/install -m 0444 ${passed} ${selected}"
            ++ ["${gate} await ${gateSettings}"];
        };
      };
      systemd.services.version = {
        description = "Hold ${name} of ${unit} until its API servers run its version";
        serviceConfig = {
          Type = "exec";
          RemainAfterExit = true;
          # Root starts the held unit.
          DynamicUser = false;
          User = "root";
          SupplementaryGroups = lib.unique (map (s: s.group) (k.apiSecrets cfg.api));
          RuntimeDirectory = lib.removePrefix "/run/" directory;
          RuntimeDirectoryPreserve = true;
          ExecStart = "${gate} ${gateSettings}";
          Restart = "on-failure";
          RestartSec = "10s";
        };
      };
      idr.telemetry = {
        metrics.version = {
          format = "prometheus";
          file = metrics;
        };
        alerts.idr-kubernetes-control-plane.rules.IdrKubernetesControlPlaneVersionHeld = lib.mapAttrsRecursive (_: lib.mkDefault) {
          expr = ''idr_kubernetes_control_plane_version_waiting_seconds{source="${unit}"} > 900'';
          annotations.summary = "{{ $labels.source }} {{ $labels.client_version }} on {{ $labels.machine }} has waited {{ $value | humanizeDuration }} for the API servers ({{ $labels.reason }} {{ $labels.server }} {{ $labels.server_version }}). Its API servers must run the same or the next minor version.";
        };
      };
    }
  ];
}
