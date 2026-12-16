top: {
  config,
  lib,
  options,
  systemdPackage,
  ...
}: let
  inherit (lib) mkOption types;
  inherit (top.idr-lib) isIPv4 isIPv6 isSecret;
  k = top.idr-lib.kubernetes;
  pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
  cfg = config.idr.kubelet;
  unit = config.systemd.unitName;
  workerDaemon = import ../lib/worker-daemon.nix;
  directory = "idr-kubelet/${unit}";
  state = "/var/lib/${directory}";
  run = "/run/${directory}";
  kubeconfigPath = "${run}/kubeconfig";
  local = options.idr ? local-pods;
  worker =
    if local
    then {
      flags = {};
      secrets = [];
      # BuildAuth requires an authenticator even without the HTTP servers.
      settings = {
        enableServer = false;
        readOnlyPort = 0;
        healthzPort = 0;
        authentication = {
          anonymous.enabled = true;
          webhook.enabled = false;
        };
        authorization.mode = "AlwaysAllow";
        registerNode = false;
        rotateCertificates = false;
        serverTLSBootstrap = false;
        staticPodURL = "";
        staticPodURLHeader = {};
      };
    }
    else
      k.worker {
        inherit pkgs kubeconfigPath;
        inherit (cfg) credentials;
      };
  automatic = !local && cfg.credentials.mode == "automatic";
  issuers =
    if automatic
    then cfg.credentials.issuers
    else null;
  trusting = issuers != null;
  trustDirectory = "/run/${unit}-trust";
  trustMetrics = "${trustDirectory}/metrics.prom";
  trust = pkgs.writers.writeNu "kubelet-trust" {
    makeWrapperArgs = ["--prefix" "PATH" ":" (lib.makeBinPath [pkgs.openssl pkgs.coreutils systemdPackage])];
  } (builtins.readFile ./trust.nu);
  trustSettings = pkgs.writeText "kubelet-trust-${unit}.json" (builtins.toJSON {
    inherit unit pki;
    # With identityFile, kubelet's directory is named after the Node that
    # the file names, which is the only one below pki.
    directories =
      if fromFile
      then null
      else [paths.certDir];
    # With a declared serving certificate, kubelet does not use one that it
    # requested earlier.
    kinds = ["client"] ++ lib.optional (cfg.credentials.serving == null) "serving";
    issuers = lib.mapAttrs (_: bundle: "${bundle}") (lib.optionalAttrs trusting issuers);
    declared = cfg.declaredAuthorities;
    kept = "${state}/authorities.json";
    state = trustDirectory;
    metrics = trustMetrics;
  });
  own = ''source="${unit}"'';
  alerts = {
    # Kubelet requests the next certificate after 70 to 90 per cent of the
    # validity of the current one.
    IdrKubeletCertificateExpiring = {
      expr = "idr_kubelet_certificate_expiry_seconds{${own}} - time() < (idr_kubelet_certificate_expiry_seconds{${own}} - idr_kubelet_certificate_start_seconds{${own}}) / 20";
      annotations.summary = "The {{ $labels.certificate }} certificate of {{ $labels.source }} on {{ $labels.machine }} expires in {{ $value | humanizeDuration }}. The cluster has not issued the next one: check the kubelet's requests, their approval and the controller manager's signers.";
    };
    IdrKubeletCertificateMissing = {
      expr = "idr_kubelet_certificate_present{${own}} == 0";
      for = "15m";
      annotations.summary = "{{ $labels.source }} on {{ $labels.machine }} has no {{ $labels.certificate }} certificate. The cluster has not issued one: check the kubelet's requests, their approval and the controller manager's signers.";
    };
    IdrKubeletCertificatesSetAside = {
      expr = "increase(idr_kubelet_certificates_set_aside_total{${own}}[1h]) > 3";
      annotations.summary = "{{ $labels.source }} on {{ $labels.machine }} set aside {{ $value }} {{ $labels.certificate }} certificates within an hour: the cluster issues them with an authority that its issuers do not contain.";
    };
  };
  fromFile = cfg.identityFile != null;
  # Build-time validation still exercises the managed flags. The launcher
  # replaces these inputs from a single snapshot in the worker namespace.
  name =
    if cfg.nodeName == null
    then "worker.invalid"
    else cfg.nodeName;
  ips =
    if cfg.nodeIPs == null
    then ["127.0.0.1"]
    else cfg.nodeIPs;
  pki = "${state}/pki";
  # Null removes an optional setting. Apply listener defaults after removal.
  defined = lib.filterAttrs (_: value: value != null);
  native = defined cfg.settings;
  inherit (config.idr) slice;
  # Kubelet takes cgroupfs components even with the systemd driver and
  # appends kubepods itself. A dash within a component becomes an underscore.
  cgroupRoot = "/" + lib.replaceStrings ["-" "_"] ["/" "-"] slice.name;
  root = "/var/lib/kubelet";
  paths =
    {
      inherit root;
      certDir =
        if fromFile
        then "${run}/pki"
        else "${pki}/${lib.optionalString local "_local."}${name}";
      podLogsDir = native.podLogsDir or "/var/log/${directory}/pods";
    }
    // lib.optionalAttrs (!local) {
      kubeconfig = worker.flags.kubeconfig;
    };
  # Device plugins always use /var/lib/kubelet/device-plugins. CSI and
  # kubelet pass absolute paths to the CRI, including mounts below pods/.
  runtimeMounts = {
    "${unit}-pods" = {
      target = root;
      propagation = "bidirectional";
      onChange = "restart";
    };
    "${unit}-logs".target = "/var/log/containers";
  };
  inherit
    (top.idr-lib.types.jsonMergedBy {
      key = _: null;
      atomTypes = [top.idr-lib.types.settingsSecret];
    })
    json
    ;
  ranges = cfg.podRanges;
  # The worker's root traverses the state directory to its own root/ and pki/.
  stateMode =
    if isolated
    then "0711"
    else "0700";
  # In a user namespace of its own, kubelet manages the Pod cgroups below
  # the runtime's delegated cgroup directly. KubeletInUserNamespace is on
  # by default from Kubernetes 1.37.
  isolated = ranges != null && ranges.launcher != null;
  number = flagName: setting: let
    raw = valueOf (cfg.flags.${flagName} or native.${setting} or 0);
  in
    if builtins.match "[0-9]+" raw != null
    then lib.toIntBase10 raw
    else 0;
  maxOpenFiles = number "max-open-files" "maxOpenFiles";
  manageChains = let
    setting = cfg.flags.make-iptables-util-chains or native.makeIPTablesUtilChains or true;
  in
    !(lib.elem (lib.toLower (valueOf setting)) ["false" "f" "0"]);
  lowPort = flagName: setting: let
    port = number flagName setting;
  in
    port > 0 && port < 1024;
  kubeletService = settings: let
    daemon = workerDaemon isolated settings;
    # prepare.nu enables controllers in each parent of the Pods' cgroup.
    # The first component is empty for the root. Preserve literal escapes
    # in slice names through systemd's path parser.
    parents = lib.init (lib.splitString "/" ranges.cgroupRoot);
    controllerFiles = lib.imap1 (n: _: let
      path = lib.concatStringsSep "/" (lib.take n parents);
    in "/sys/fs/cgroup${lib.escape ["\\"] path}/cgroup.subtree_control")
    parents;
  in
    if !isolated
    then
      top.idr-lib.hardening.hostMounts (daemon
        // {
          # The worker slice controls access to devices. Kubelet mounts
          # volumes and sets SGID on directories for fsGroup.
          DevicePolicy = lib.mkDefault "auto";
          RestrictSUIDSGID = false;
          ProtectClock = true;
          RestrictNamespaces = "user mnt";
          RestrictAddressFamilies = ["AF_UNIX" "AF_INET" "AF_INET6" "AF_NETLINK"];
          SystemCallFilter = ["@system-service" "@mount" "bpf" "~pivot_root" "~userfaultfd"];
          # The host OOM watcher opens /dev/kmsg, checks PID 1's namespace
          # and adjusts scores. Kubelet also maintains its iptables chains.
          CapabilityBoundingSet =
            [
              "CAP_CHOWN"
              "CAP_DAC_OVERRIDE"
              "CAP_FOWNER"
              "CAP_FSETID"
              "CAP_SYS_ADMIN"
              "CAP_SYS_PTRACE"
              "CAP_SYS_RESOURCE"
              "CAP_SYSLOG"
            ]
            ++ lib.optional manageChains "CAP_NET_ADMIN"
            ++ lib.optional (lowPort "port" "port" || lowPort "healthz-port" "healthzPort" || lowPort "read-only-port" "readOnlyPort") "CAP_NET_BIND_SERVICE";
        })
    else
      top.idr-lib.hardening.network (daemon
        // {
          DynamicUser = false;
          # The launcher joins these namespaces and prepares ID-mapped
          # volume mounts. Kubelet mounts volumes and sets SGID for fsGroup.
          RestrictNamespaces = "user mnt ipc uts pid";
          RestrictSUIDSGID = false;
          SystemCallFilter = ["@system-service" "@mount" "~@keyring" "~@memlock" "~@resources" "~pivot_root" "~userfaultfd"];
          ProtectSystem = "strict";
          ProtectControlGroups = true;
          # The version gate runs before the worker creates this directory.
          ReadWritePaths = ["-${dirOf ranges.directory}"] ++ controllerFiles;
          # Kubelet stays in its unit. Only containerd needs to signal
          # a predecessor in a different cgroup.
          CapabilityBoundingSet = lib.remove "CAP_KILL" daemon.CapabilityBoundingSet;
        });
  managed =
    {
      apiVersion = "kubelet.config.k8s.io/v1beta1";
      kind = "KubeletConfiguration";
      cgroupDriver =
        if isolated
        then "cgroupfs"
        else "systemd";
      cgroupsPerQOS = true;
      cgroupRoot =
        if isolated
        then ranges.cgroupRoot
        else cgroupRoot;
    }
    // worker.settings;
  settings = lib.recursiveUpdate ({
      enableServer = false;
      enableSystemLogHandler = false;
      address = lib.head ips;
      healthzPort = 0;
      inherit (paths) podLogsDir;
    }
    // native)
  managed;
  rendered = top.idr-lib.secretSettings {
    inherit pkgs settings;
    name = "kubelet";
  };
  flagSecrets = lib.filter isSecret (lib.attrValues cfg.flags);
  managedFlags =
    worker.flags
    // {
      config = toString rendered.placeholders;
      root-dir = paths.root;
      cert-dir = paths.certDir;
      hostname-override = name;
      node-ip = lib.concatStringsSep "," ips;
    };
  valueOf = value:
    if isSecret value
    then toString value.path
    else if builtins.isPath value || lib.isDerivation value
    then "${value}"
    else lib.generators.mkValueStringDefault {} value;
  flags = cfg.flags // managedFlags;
  runtimeBind = fromFile && (native.address or "") == "" && !(cfg.flags ? address);
  runtimeFlags =
    removeAttrs flags ["hostname-override" "node-ip" "cert-dir"]
    // lib.optionalAttrs runtimeBind {config = "${run}/kubelet.json";};
  flag = name: valueOf (flags.${name} or "");
  argv = lib.mapAttrsToList (name: value: "--${name}=${valueOf value}");
  command =
    ["${cfg.package}/bin/kubelet"]
    ++ argv (
      if fromFile
      then runtimeFlags
      else flags
    );
  # Paths outside the store that a value names, also as a Unix socket.
  outside = value:
    if lib.isDerivation value || builtins.isPath value
    then []
    else if lib.isAttrs value
    then lib.concatMap outside (lib.attrValues value)
    else if lib.isList value
    then lib.concatMap outside value
    else
      lib.filter (path: lib.hasPrefix "/" path && !lib.hasPrefix "${builtins.storeDir}/" path)
      (lib.optional (lib.isString value) (lib.removePrefix "unix://" value));
  reserved =
    lib.intersectLists (lib.attrNames native) (lib.remove "authentication" (lib.attrNames managed) ++ ["tlsCertFile" "tlsPrivateKeyFile" "kubeletCgroups" "systemCgroups"])
    ++ lib.optional (local && native ? authentication) "authentication"
    ++ lib.optional (native ? authentication.x509.clientCAFile) "authentication.x509.clientCAFile";
  reservedFlags = lib.filter (name:
    builtins.match "[a-z][a-z0-9-]*" name
    == null
    || managedFlags ? ${name}
    || lib.elem name [
      "bootstrap-kubeconfig"
      "container-runtime-endpoint"
      "image-service-endpoint"
      "cgroup-root"
      "cgroup-driver"
      "cgroups-per-qos"
      "kubelet-cgroups"
      "system-cgroups"
      "feature-gates"
      "cpu-manager-policy"
      "cpu-manager-policy-options"
      "reserved-cpus"
      "system-reserved"
      "kube-reserved"
      "memory-manager-policy"
      "reserved-memory"
      "topology-manager-policy"
      "topology-manager-policy-options"
      "topology-manager-scope"
      "rotate-certificates"
      "rotate-server-certificates"
      "tls-cert-file"
      "tls-private-key-file"
      "client-ca-file"
      "help"
      "version"
    ]) (lib.attrNames cfg.flags);
  endpoint = native.containerRuntimeEndpoint or "";
  socket = lib.removePrefix "unix://" endpoint;
  normal = path:
    lib.hasPrefix "/" path && lib.all (part: !lib.elem part ["" "." ".."]) (lib.tail (lib.splitString "/" path));
  prepare = pkgs.writers.writeNu "prepare-kubelet" {
    makeWrapperArgs = ["--prefix" "PATH" ":" (lib.makeBinPath [pkgs.cri-tools])];
  } (builtins.readFile ./prepare.nu);
  budget =
    if cfg.flags ? config-dir
    then valueOf cfg.flags.config-dir
    else null;
  budgetValidator = lib.getExe (pkgs.callPackage ./budget {});
  budgetFlags =
    argv (lib.filterAttrs (key: _: lib.elem key ["eviction-hard" "experimental-allocatable-ignore-eviction"]) cfg.flags)
    ++ lib.optional (cfg.maxPodsLimit != null) "--max-pods-limit=${toString cfg.maxPodsLimit}";
  immutableBudget =
    if budget != null && lib.hasPrefix "${builtins.storeDir}/" budget
    then budget
    else cfg.budgetSource;
  required = lib.sort builtins.lessThan (lib.unique cfg.requiredReservations);
  staticCPU = (native.cpuManagerPolicy or "none") == "static";
  numaReservations = native.reservedMemory or [];
  # With an explicit set kubelet replaces systemReserved.cpu and drops
  # kubeReserved.cpu. Otherwise the sum determines the checkpoint's CPUs.
  countedCPU = staticCPU && (native.reservedSystemCPUs or "") == "";
  reservations = map (name: defined (native.${name} or {})) ["systemReserved" "kubeReserved"];
  cpuReservations = map (r: r.cpu or null) reservations;
  validReservations = lib.all (r:
    lib.all (key: let
      value = r.${key};
    in
      lib.elem key ["cpu" "memory" "ephemeral-storage" "pid"]
      && lib.isString value
      && builtins.match "[^-[:space:]][^[:space:]]*" value != null) (lib.attrNames r))
  reservations;
  preparation = pkgs.writeText "kubelet-start.json" (builtins.toJSON {
    inherit endpoint pki;
    selected = cfg.selectedFile;
    driver =
      if isolated
      then "cgroupfs"
      else "systemd";
    root =
      if isolated
      then "${state}/root"
      else root;
    cgroupRoot =
      if isolated
      then ranges.cgroupRoot
      else null;
    checker = budgetValidator;
    checkerFlags = budgetFlags;
    budget =
      if budget == null
      then null
      else {
        inherit required;
        directory = budget;
      };
    # The checkpoints of the static managers pin their reservations.
    derive = {
      cpu = !staticCPU && (native.reservedSystemCPUs or "") == "";
      memory = (native.memoryManagerPolicy or "") != "Static";
    };
    inherit (paths) podLogsDir certDir;
    inherit (cfg) identityFile;
    bind =
      if runtimeBind
      then {
        template = managedFlags.config;
        output = runtimeFlags.config;
      }
      else null;
  });
  drainTriggers = [
    (builtins.toJSON ({
        inherit endpoint;
        inherit (paths) podLogsDir;
        policy =
          lib.getAttrs (lib.intersectLists (lib.attrNames native) [
            "imageServiceEndpoint"
            "cpuManagerPolicy"
            "cpuManagerPolicyOptions"
            "reservedSystemCPUs"
            "memoryManagerPolicy"
            "reservedMemory"
            "topologyManagerPolicy"
            "topologyManagerPolicyOptions"
            "topologyManagerScope"
          ])
          native;
      }
      // (
        if fromFile
        then {inherit (cfg) identityFile;}
        else {inherit (cfg) nodeName;}
      )
      // lib.optionalAttrs local {localPods = true;}
      # Ownership below the kubelet root changes with the user namespace.
      // lib.optionalAttrs isolated {userNamespace = true;}
      // lib.optionalAttrs countedCPU {inherit cpuReservations;}
      # Before an isolated turn kubelet could see a new base with the
      # previous selection. Couple changes to the base, never the bundle.
      // lib.optionalAttrs (cfg.budgetSource != null) {
        budgetBase = {
          inherit budget required budgetFlags;
          settings = lib.filterAttrs (key: _:
            lib.elem key [
              "systemReserved"
              "kubeReserved"
              "maxPods"
              "podPidsLimit"
              "evictionHard"
              "mergeDefaultEvictionSettings"
            ])
          native;
        };
      }
      # Both static managers reconstruct pod-level allocations differently
      # with this beta gate. A disabled default needs no new trigger.
      // lib.optionalAttrs ((staticCPU || (native.memoryManagerPolicy or "") == "Static")
        && (gates.PodLevelResourceManagers or (gates.AllBeta or false))) {podLevelResourceManagers = true;}))
  ];
  # kubeadm only strictly decodes component configurations alongside an
  # init or cluster document. Keep its version and network discovery offline.
  checkConfig = pkgs.concatText "kubelet-validation.yaml" [
    (pkgs.writeText "kubeadm.yaml" ''
      apiVersion: kubeadm.k8s.io/v1beta4
      kind: ClusterConfiguration
      kubernetesVersion: v${cfg.package.version}
      ---
      apiVersion: kubeadm.k8s.io/v1beta4
      kind: InitConfiguration
      nodeRegistration:
        name: worker
      localAPIEndpoint:
        advertiseAddress: 10.0.0.1
      ---
    '')
    rendered.placeholders
  ];
  # --version exits before ValidateKubeletConfiguration. An impossible lock
  # stops the real binary after validation and before it constructs clients.
  # The build sandbox lacks /sys/fs/cgroup. Leave the two OS-dependent
  # cgroup version checks to the target. kubeadm checks the original types.
  validationFlags =
    removeAttrs flags ["config-dir"]
    // {
      fail-cgroupv1 = false;
    }
    # InitializeTLS writes a self-signed pair before the validation lock
    # even though the standalone server is disabled.
    // lib.optionalAttrs local {cert-dir = ".";}
    // lib.optionalAttrs (settings ? singleProcessOOMKill) {
      config =
        toString (pkgs.writeText "validate-kubelet.json" (builtins.toJSON
            (removeAttrs (top.idr-lib.mapSettingsSecrets (_: "secret") settings) ["singleProcessOOMKill"])));
    };
  validate = pkgs.writers.writeNu "validate-kubelet" ''
    def --wrapped main [kubelet: path, ...args: string] {
      let check = (^$kubelet ...$args --lock-file=/dev/null/kubelet-check | complete)
      if $check.exit_code == 0 or not ($check.stderr | lines | last | str contains 'unable to acquire file lock on') {
        error make {msg: $"Kubelet validation failed: ($check.stderr)"}
      }
    }
  '';
  checkInputs = source: let
    checkedFlags = validationFlags // lib.optionalAttrs (source != null) {config-dir = source;};
    partial = source == null && budget != null;
    dimensions = lib.optionals (!partial) required;
  in ''
    ${budgetValidator} ${lib.escapeShellArgs budgetFlags} ${lib.optionalString partial "--partial"} ${managedFlags.config} ${lib.escapeShellArg (
      if source == null
      then ""
      else source
    )} ${lib.escapeShellArgs dimensions}
    ${validate} ${cfg.package}/bin/kubelet ${lib.escapeShellArgs (argv checkedFlags)}
  '';
  check = pkgs.runCommand "check-kubelet-configuration" {} ''
    ${cfg.package}/bin/kubeadm config validate --config=${checkConfig} > "$out"
    ${checkInputs null}
  '';
  gates = defined (native.featureGates or {});
  reload = gates.ReloadKubeletServerCertificateFile or (gates.AllBeta or true);
  sameKey = a: b:
    a.path
    == b.path
    || ((a.source.sopsFile or null)
      != null
      && toString a.source.sopsFile == toString (b.source.sopsFile or null)
      && a.source.key == b.source.key);
  secretTargets = secrets: lib.unique (map (s: s.restartTarget) secrets);
  daemonSecrets = worker.secrets ++ flagSecrets;
  address = ip:
    if isIPv4 ip
    then ip != "0.0.0.0" && builtins.match "(127|169\\.254|22[4-9]|23[0-9])\\..*" ip == null
    else
      isIPv6 ip
      && (lib.hasInfix "." ip
        || builtins.match "(0:0:0:0:0:0:0:[01]|ff[0-9a-f]{2}:.*|fe[89ab][0-9a-f]:.*)" (lib.network.ipv6.fromString ip).address == null);
in {
  key = toString ./service-module.nix;
  imports = [top.self.modules.service.telemetry];
  options.idr.kubelet = {
    declaredAuthorities = mkOption {
      type = types.nullOr types.externalPath;
      default = null;
      internal = true;
      description = "File in which the mesh delivers the public worker authorities followed by the API servers.";
    };
    package = lib.mkPackageOption pkgs "kubernetes" {};
    nodeName = mkOption {
      type = types.nullOr (types.addCheck (types.strMatching "[a-z0-9]([a-z0-9-]*[a-z0-9])?(\\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)*") (n: builtins.stringLength n <= 63));
      default = null;
      description = "Stable Kubernetes Node name and hostname label, matching the authenticated node identity.";
    };
    nodeIPs = mkOption {
      type = types.nullOr (types.nonEmptyListOf types.str);
      default = null;
      description = "One node IP or an ordered pair of IPv4 and IPv6 addresses assigned in this namespace.";
    };
    identityFile = mkOption {
      type = types.nullOr types.externalPath;
      default = null;
      description = "Dedicated runtime path of the parent worker's version 1 JSON identity, read at each start instead of nodeName and nodeIPs.";
    };
    credentials = mkOption {
      type =
        if local
        then types.nullOr k.types.worker
        else k.types.worker;
      description = "API connection, client enrollment and independent HTTPS serving credentials. Only the local-pods service sets this to null.";
    };
    settings = mkOption {
      type = types.attrsOf json;
      default = {};
      description = ''
        KubeletConfiguration fields, including the required containerRuntimeEndpoint.
        HTTPS and health listeners default to off. HTTPS binds to the first node IP
        when enabled. The module sets the API version, kind, TLS files, rotation
        and systemd cgroup hierarchy. Kubelet logs configuration values,
        including static Pod HTTP headers. Keep all values public.
      '';
    };
    flags = mkOption {
      type = types.attrsOf (types.oneOf [types.str types.bool types.int types.path top.idr-lib.types.settingsSecret]);
      default = {};
      description = "Additional kubelet flags without --, such as node-labels. A secret supplies its file path. Use settings for feature gates, manager policies and resource reservations. The config-dir flag is reserved for resource budget drop-ins.";
    };
    selectedFile = mkOption {
      type = types.nullOr types.externalPath;
      default = null;
      internal = true;
      description = "Runtime path of the program to run instead of this configuration's own one. Set by kubernetes-node, whose maintenance replaces it.";
    };
    program = mkOption {
      type = types.raw;
      readOnly = true;
      internal = true;
      description = "Content of a selectedFile that runs this configuration's kubelet: its command, its minor version of Kubernetes and what it needs from the running system.";
    };
    budgetSource = mkOption {
      type = types.nullOr (types.addCheck types.path (p: lib.hasPrefix "${builtins.storeDir}/" "${p}" && normal "${p}"));
      default = null;
      description = "Immutable budget directory in the Nix store to check before deployment. Keep flags.config-dir at the runtime selection path.";
    };
    requiredReservations = mkOption {
      type = types.listOf (types.enum ["cpu" "memory"]);
      default = [];
      description = "Resources for which the merged configuration must reserve a positive quantity. An explicit reservedSystemCPUs set satisfies cpu.";
    };
    podRanges = mkOption {
      type = types.nullOr (types.submodule {
        options = {
          directory = mkOption {
            type = types.str;
            description = "Runtime directory holding the subuid and subgid files with this kubelet's Pod ranges, and a passwd file with the account kubelet that they belong to.";
          };
          expose = mkOption {
            type = types.listOf types.str;
            description = "Host command that sizes the Pod ranges for kubelet's flags, given after --.";
          };
          launcher = mkOption {
            type = types.nullOr (types.listOf types.str);
            default = null;
            description = "Command prefix that starts kubelet in the worker's user namespace. Null runs kubelet as host root.";
          };
          cgroupRoot = mkOption {
            type = types.nullOr types.str;
            default = null;
            description = "cgroupfs path, below the hierarchy's root, of the cgroup that holds the runtime and its Pods with a launcher.";
          };
        };
      });
      default = null;
      internal = true;
      description = "Pod user namespace ranges reserved for this kubelet. Set by kubernetes-node.";
    };
    workerLayout = mkOption {
      type = types.raw;
      readOnly = true;
      internal = true;
      description = "Directories, binds, ID-mapped views and launcher role of this kubelet inside a worker with a user namespace.";
    };
    maxPodsLimit = mkOption {
      type = types.nullOr types.ints.positive;
      default = null;
      internal = true;
      description = "Upper limit of the effective maxPods, the worker's Pod slots or mesh capacity. Checked at evaluation, for budgets at build time and at start.";
    };
    stateMode = mkOption {
      type = types.str;
      readOnly = true;
      internal = true;
      description = "Mode of the kubelet state directory.";
    };
    budgetCheck = mkOption {
      type = types.nullOr types.package;
      internal = true;
      readOnly = true;
      description = "Machine build check for the proposed budget, independent of the running unit.";
    };
    paths = mkOption {
      readOnly = true;
      type = types.attrsOf types.str;
      description = "Effective root, certDir, podLogsDir and kubeconfig paths in the kubelet service. With identityFile, certDir is a runtime link to the persistent directory.";
    };
    runtimeMounts = mkOption {
      readOnly = true;
      type = types.attrsOf types.raw;
      description = "Mount declarations to merge into the CRI runtime's idr.sharedMounts.";
    };
    drainTriggers = mkOption {
      readOnly = true;
      type = types.listOf types.str;
      description = "Identity and policy inputs to include in the worker's and runtime's idr.drain.triggers.";
    };
  };

  config = {
    assertions = [
      {
        assertion = lib.isString endpoint && lib.hasPrefix "unix://" endpoint && normal socket && builtins.match "[^?#%[:cntrl:]]+" socket != null && builtins.stringLength socket < 108;
        message = "kubelet ${unit} needs settings.containerRuntimeEndpoint with a normalized Unix socket path under 108 bytes (unix:///...), without query, fragment or URL escapes.";
      }
      {
        assertion = normal paths.podLogsDir;
        message = "kubelet ${unit} needs a dedicated, normalized absolute podLogsDir.";
      }
      {
        # makePodSourceConfig logs the entire header map even though
        # marshalKubeletConfigForLog masks it in the initial settings dump.
        assertion = rendered.secrets == [];
        message = "kubelet ${unit} logs configuration values, including staticPodURLHeader. Use credentials for TLS and keep settings public.";
      }
      {
        assertion = budget == null || (lib.isStringLike cfg.flags.config-dir && normal budget);
        message = "kubelet ${unit} needs an absolute directory for flags.config-dir.";
      }
      {
        assertion = cfg.budgetSource == null || (budget != null && !lib.hasPrefix "${builtins.storeDir}/" budget);
        message = "kubelet ${unit} needs a stable flags.config-dir outside the store when using budgetSource.";
      }
      {
        assertion = !(cfg.flags ? max-pods && (budget != null || cfg.maxPodsLimit != null)) && !(cfg.flags ? pod-max-pids && budget != null);
        message = "kubelet ${unit} needs maxPods and podPidsLimit in settings or the budget. CLI flags would override the budget and the worker's Pod slots.";
      }
      {
        assertion = lib.elem (native.cpuManagerPolicy or "") ["" "none" "static"] && lib.elem (native.memoryManagerPolicy or "") ["" "None" "Static"];
        message = "kubelet ${unit} on Linux supports cpuManagerPolicy none or static and memoryManagerPolicy None or Static (case sensitive).";
      }
      # The manager constructors and credential plugin registration run
      # after the validation lock. Check the inputs known before deployment.
      {
        # convertReserved casts each signed quantity to uint64 after checking
        # only the sum. A negative per-node limit can pass that total check.
        assertion =
          (native.memoryManagerPolicy or "")
          != "Static"
          || (
            lib.any (r: (r.limits.memory or null) != null) numaReservations
            && lib.all (r: lib.all (q: !lib.hasPrefix "-" (lib.trim (toString q))) (lib.attrValues (r.limits or {}))) numaReservations
          );
        message = "kubelet ${unit} with Static memory management needs positive reservedMemory limits including limits.memory for a NUMA node.";
      }
      {
        assertion = staticCPU || defined (native.cpuManagerPolicyOptions or {}) == {};
        message = "kubelet ${unit} needs cpuManagerPolicy = static to use cpuManagerPolicyOptions.";
      }
      {
        assertion = (flag "image-credential-provider-config" != "") == (flag "image-credential-provider-bin-dir" != "");
        message = "kubelet ${unit} needs image-credential-provider-config and image-credential-provider-bin-dir together.";
      }
      {
        assertion = flag "lock-file" != "" || !lib.elem (lib.toLower (flag "exit-on-lock-contention")) ["true" "t" "1"];
        message = "kubelet ${unit} needs a nonempty lock-file when exit-on-lock-contention is enabled.";
      }
      {
        assertion = validReservations;
        message = "kubelet ${unit} systemReserved and kubeReserved accept non-negative quantity strings for cpu, memory, ephemeral-storage and pid.";
      }
      {
        assertion = !countedCPU || lib.any (cpu: lib.isString cpu && builtins.match "[+0.]*[1-9].*" cpu != null) cpuReservations;
        message = "kubelet ${unit} with static CPU management needs reservedSystemCPUs or a positive CPU reservation in settings.";
      }
      {
        assertion =
          if fromFile
          then cfg.nodeName == null && cfg.nodeIPs == null && normal cfg.identityFile
          else cfg.nodeName != null && cfg.nodeIPs != null;
        message = "kubelet ${unit} needs either nodeName and nodeIPs together or a dedicated normalized identityFile.";
      }
      {
        assertion = cfg.nodeIPs == null || (lib.all address cfg.nodeIPs && lib.allUnique (map isIPv4 cfg.nodeIPs));
        message = "kubelet ${unit} needs one assigned node IP per address family.";
      }
      {
        assertion = reserved == [] && reservedFlags == [];
        message = "kubelet ${unit} has invalid or module-managed flags or settings: ${lib.concatStringsSep ", " (reserved ++ reservedFlags)}.";
      }
      {
        assertion = cfg.maxPodsLimit == null || budget != null || (native.maxPods or 110) <= cfg.maxPodsLimit;
        message = "kubelet ${unit}: maxPods ${toString (native.maxPods or 110)} exceeds the ${toString cfg.maxPodsLimit} Pods that the worker can run. Raise the worker's podSlots, or podMeshCapacity on a Pod mesh worker, or lower maxPods.";
      }
      {
        assertion = slice.enable;
        message = "kubelet ${unit} needs its worker slice enabled.";
      }
      {
        assertion = !local || (cfg.credentials == null && !fromFile && cfg.flags == {});
        message = "Use credentials for authenticated kubelets. Only local-pods runs without credentials, identityFile or additional flags.";
      }
      {
        assertion = local || cfg.credentials.serving == null || (cfg.credentials.api.client or null) == null || !sameKey cfg.credentials.serving.certKey cfg.credentials.api.client.certKey;
        message = "kubelet ${unit} needs separate keys for client and server authentication.";
      }
      {
        assertion = !automatic || trusting;
        message = "kubelet ${unit} enrolls automatically and needs credentials.issuers, the bundles of the authorities that the cluster deploys for kubelet certificates, to enroll again when one is replaced at once.";
      }
    ];
    idr.kubelet = {inherit paths runtimeMounts drainTriggers stateMode;};
    idr.kubelet.program = {
      version = 1;
      kubernetes = lib.versions.majorMinor cfg.package.version;
      inherit command;
      # The kubeconfig names the secrets.
      paths = lib.sort builtins.lessThan (lib.unique (outside settings ++ outside (map valueOf (lib.attrValues runtimeFlags)) ++ map (s: s.path) daemonSecrets));
      # With a budget, only the start knows the merged maxPods.
      maxPods =
        if budget == null
        then native.maxPods or 110
        else null;
      podSlots = cfg.maxPodsLimit;
      reservations =
        if budget == null
        then null
        else required;
    };
    idr.kubelet.workerLayout = {
      owned = [
        {
          path = "${state}/root";
          mode = 488;
          recursive = true;
        }
        {
          path = "${state}/root/pods";
          mode = 488;
        }
        {
          path = pki;
          mode = 448;
          recursive = true;
        }
        {
          path = paths.podLogsDir;
          mode = 488;
          recursive = true;
        }
        {
          path = "/var/log/${directory}/containers";
          mode = 488;
          recursive = true;
        }
      ];
      binds = [
        {
          source = "${state}/root";
          target = root;
          shared = true;
        }
        {
          source = "/var/log/${directory}/containers";
          target = "/var/log/containers";
        }
      ];
      # Files of emptyDir, ConfigMap and other volumes on kubelet's disk.
      views = [
        {
          name = "pods";
          source = "${state}/root/pods";
          path = "${root}/pods";
          mapping = "worker";
          writable = true;
        }
      ];
      # prepare.nu writes these as host root before the launcher enters.
      roles.kubelet.owned = [
        {
          path = run;
          mode = 448;
          recursive = true;
        }
        {
          path = pki;
          mode = 448;
          recursive = true;
        }
      ];
    };
    # Only the drain owner switches the runtime selection. A proposed
    # bundle must not enter the unit or its restart triggers.
    idr.kubelet.budgetCheck =
      if immutableBudget == null
      then null
      else
        pkgs.runCommand "check-kubelet-budget-${unit}" {} ''
          ${checkInputs "${immutableBudget}"}
          touch "$out"
        '';
    # Kubelet mounts Pod volumes, accesses host devices and manages cgroups.
    idr.preset.enable = false;
    idr.network.confine = false;
    idr.slice.enable = true;
    idr.stateDirectories.default = state;
    idr.sharedMounts = lib.mkIf (!isolated) (lib.recursiveUpdate runtimeMounts {
      "${unit}-pods" = {
        source = "${state}/root";
        requires = ["${unit}-storage.service"];
      };
      "${unit}-logs" = {
        source = "/var/log/${directory}/containers";
        create = {
          enable = true;
          group = "root";
          mode = "0750";
          defaultAcl = false;
        };
      };
    });
    idr.secrets-used = daemonSecrets;
    idr.secrets-restarts = secretTargets (flagSecrets ++ lib.optionals (!local && !reload) (k.leafSecrets cfg.credentials.serving));
    idr.drain = {
      triggers = drainTriggers;
      check = lib.mkDefault [
        (pkgs.writers.writeNu "require-kubelet-drain" ''
          error make {msg: "Drain the worker and stop kubelet before a disruptive switch"}
        '')
      ];
    };

    # The CRI may start first. Both units need the tree before either
    # command runs, including when a data directory maps the whole state.
    systemd.services.storage = {
      description = "Prepare kubelet storage for ${unit}";
      # Its mount guard owns submounts still held by surviving Pods.
      restartIfChanged = false;
      serviceConfig = top.idr-lib.hardening.service {
        Type = "oneshot";
        DynamicUser = false;
        PrivateNetwork = true;
        RestrictAddressFamilies = ["none"];
        RemainAfterExit = true;
        # The worker's root owns root/ in a user namespace. systemd would
        # hand it back to host root recursively, so the worker prepares it.
        StateDirectory = [directory] ++ lib.optional (!isolated) "${directory}/root";
        StateDirectoryMode = stateMode;
        ExecStart = "${pkgs.coreutils}/bin/true";
      };
    };
    # Runs before each start of kubelet, after each deployment and when
    # kubelet changes a certificate.
    systemd.services.trust = {
      enable = trusting;
      description = "Check the certificates of ${unit} against the deployed authorities";
      wantedBy = ["multi-user.target"];
      unitConfig = {
        RequiresMountsFor = [state];
        StartLimitIntervalSec = 0;
      };
      serviceConfig = top.idr-lib.hardening.service {
        Type = "oneshot";
        DynamicUser = false;
        User = "root";
        # The certificates of an isolated worker belong to its own root.
        CapabilityBoundingSet = ["CAP_DAC_OVERRIDE" "CAP_DAC_READ_SEARCH"];
        PrivateNetwork = true;
        RuntimeDirectory = lib.removePrefix "/run/" trustDirectory;
        RuntimeDirectoryPreserve = true;
        ReadWritePaths = ["-${state}"];
        ExecStart = lib.mkIf trusting "${trust} ${trustSettings}";
      };
    };
    # A declaration that changes during a check needs another look.
    systemd.services.trust-again = {
      enable = trusting;
      after = ["${unit}-trust.service"];
      unitConfig.StartLimitIntervalSec = 0;
      serviceConfig = top.idr-lib.hardening.service {
        Type = "oneshot";
        DynamicUser = false;
        PrivateNetwork = true;
        RestrictAddressFamilies = ["AF_UNIX"];
        ExecStart = "${systemdPackage}/bin/systemctl --no-block start ${unit}-trust.service";
      };
    };
    systemd.paths.trust-again = {
      enable = trusting;
      wantedBy = ["multi-user.target"];
      pathConfig.PathChanged = [paths.certDir] ++ lib.optional (cfg.declaredAuthorities != null) cfg.declaredAuthorities;
    };
    idr.telemetry = lib.mkIf trusting {
      metrics.trust = {
        format = "prometheus";
        file = trustMetrics;
      };
      alerts.idr-kubelet.rules = lib.mapAttrsRecursive (_: lib.mkDefault) alerts;
    };
    process.argv =
      [prepare preparation]
      ++ lib.optionals isolated ranges.launcher
      ++ lib.optionals (cfg.selectedFile == null) command;
    systemd.service = {
      description = "Kubelet for ${
        if fromFile
        then unit
        else name
      }";
      # getsubids gives kubelet the Pod ranges of its own account and subuid view.
      path = [pkgs.util-linux pkgs.iptables pkgs.iproute2 pkgs.kmod systemdPackage] ++ lib.optional (ranges != null) pkgs.shadow;
      restartTriggers = [check] ++ lib.optional (cfg.selectedFile != null) (builtins.toJSON command);
      wants = secretTargets daemonSecrets ++ lib.optional trusting "${unit}-trust.service";
      after = secretTargets daemonSecrets ++ lib.optional trusting "${unit}-trust.service";
      unitConfig.StartLimitIntervalSec = 0;
      serviceConfig = kubeletService {
        # With seccomp and an explicit User=root systemd drops CAP_SETUID.
        # The launcher needs setfsuid when the number of Pod slots changes.
        User = lib.mkIf (!isolated) "root";
        Delegate = !isolated;
        Restart = "always";
        RestartSec = "5s";
        StateDirectory = directory;
        StateDirectoryMode = stateMode;
        RuntimeDirectory = directory;
        RuntimeDirectoryMode = "0700";
        # The launcher attaches the views of new Pod slots when maxPods grew.
        TimeoutStartSec = lib.mkIf isolated (lib.mkDefault 300);
        BindReadOnlyPaths = lib.mkIf (ranges != null && !isolated) (map (file: "${ranges.directory}/${file}:/etc/${file}") ["subuid" "subgid" "passwd"]);
        # It answers from the host's accounts, which lack kubelet.
        InaccessiblePaths = lib.mkIf (ranges != null && !isolated) ["-/run/nscd"];
        # The worker's root cannot lower kubelet's score as host root does
        # through oomScoreAdj. Kubelet inherits it from its launcher.
        OOMScoreAdjust = lib.mkIf isolated (lib.mkDefault (native.oomScoreAdj or (-999)));
        # Kubelet cannot raise the inherited hard limit from its user
        # namespace. An unset or zero maxOpenFiles defaults to one million.
        LimitNOFILE = lib.mkIf isolated (lib.mkDefault (
          if maxOpenFiles == 0
          then 1000000
          else maxOpenFiles
        ));
        SupplementaryGroups = lib.unique (map (s: s.group) daemonSecrets);
        # The generated kubeconfig lacks tls-server-name and otherwise
        # keeps the old server and CA. Only the rotating key store persists.
        ExecStartPre =
          lib.optionals (ranges != null && !isolated) [
            (lib.escapeShellArgs (
              if cfg.selectedFile == null
              then ranges.expose ++ ["--" "${cfg.package}/bin/kubelet"] ++ argv flags
              else [prepare "selected" cfg.selectedFile] ++ ranges.expose ++ ["--"]
            ))
            # Without the account kubelet ignores the ranges and gives Pods
            # host IDs from 65536 on.
            "${lib.getExe pkgs.getent} passwd kubelet"
          ]
          ++ lib.optional automatic "${pkgs.coreutils}/bin/rm -f ${kubeconfigPath}";
      };
    };
  };
}
