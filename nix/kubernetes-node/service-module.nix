top: {
  config,
  options,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkOption types mkDefault;
  inherit (top.idr-lib) hardening kubernetes isIPv4;
  pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
  unit = config.systemd.unitName;
  cfg = config.idr.kubernetes-node;
  mesh = config.idr.mesh;
  directory = "idr-kubernetes-node/${unit}";
  state = "/var/lib/${directory}";
  identityFile = "/run/${directory}/identity.json";
  inherit (config.services) containerd kubelet cilium;
  rt = containerd.idr.containerd;
  kl = kubelet.idr.kubelet;
  net = cilium.idr.cilium.cni;
  tunnelPools = lib.unique (cfg.transport.mesh.pools or []);
  tunnel = cilium.idr.cilium.settings;
  tunnelPort = let
    value = lib.defaultTo 0 (tunnel.tunnel-port or null);
    number =
      if lib.isString value
      then lib.toInt (lib.trim value)
      else value;
  in
    if number != 0
    then number
    else if (tunnel.tunnel-protocol or null) == "geneve"
    then 6081
    else 8472;
  enrolled = options.idr ? kubernetes-enrollment;
  en = config.idr.kubernetes-enrollment;
  drain = config.idr.kubernetes-drain;
  physical = cfg.transport.physical != null;
  transport =
    if physical
    then "physical"
    else "mesh";
  device =
    if physical
    then cfg.transport.physical.interface
    else "idr-mesh";
  address =
    if cfg.transport.mesh != null
    then cfg.transport.mesh.ipv4
    else null;
  ipv4 = physical || address != null || (enrolled && (cilium.idr.cilium.settings.enable-ipv4 or true));
  name = mesh.instanceName;
  # Kubelet reparses CLI flags after loading its configuration.
  registers =
    if kl.flags ? register-node
    then lib.elem kl.flags.register-node [true 1 "1" "t" "T" "true" "True" "TRUE"]
    else (kl.settings.registerNode or null) != false;
  startupTaint = {
    key = "idr.io/worker-starting";
    effect = "NoSchedule";
  };
  api = {inherit (cfg.api) server caFile tlsServerName;};
  authority = builtins.match "https://([a-z0-9.-]+[.]mesh)(:([1-9][0-9]{0,4}))?(/.*)?" api.server;
  port =
    if authority == null || (builtins.elemAt authority 2) == null
    then 443
    else lib.toInt (builtins.elemAt authority 2);
  kubeletPort = toString (kl.settings.port or 10250);
  id = mesh.id;
  script = name: packages:
    pkgs.writers.writeNu "kubernetes-node-${name}" {
      makeWrapperArgs = ["--prefix" "PATH" ":" (lib.makeBinPath packages)];
    } (builtins.readFile (./. + "/${name}.nu"));
  identity = script "identity" [pkgs.iproute2 pkgs.util-linux pkgs.coreutils systemdPackage];
  check = script "ready" [systemdPackage pkgs.cri-tools];
  gate = script "version" [pkgs.curl pkgs.getent systemdPackage];
  own = ''source="${unit}"'';
  host =
    if authority == null
    then ""
    else lib.head authority;
  # A mesh name is the service ID, after the instance name if any.
  apiId = lib.last (lib.splitString "." (lib.removeSuffix ".mesh" host));
  follows = peer: cfg.issuers != null && !peer.link && (peer.etcd == null || peer.etcd == mesh.cluster);
  versionDirectory = "/run/${unit}-version";
  versionPassed = "${versionDirectory}/passed";
  versionMetrics = "${versionDirectory}/metrics.prom";
  selectedKubelet = "${drain.current}/kubelet.json";
  versionSettings = pkgs.writeText "kubelet-version-${unit}.json" (builtins.toJSON {
    inherit host;
    server =
      if api.tlsServerName != null
      then api.tlsServerName
      else host;
    inherit port;
    path = lib.removeSuffix "/" (lib.defaultTo "" (
      if authority == null
      then null
      else builtins.elemAt authority 3
    ));
    caFile = "${api.caFile}";
    held = {
      name = "kubelet";
      unit = kubeletUnit;
      major = lib.toInt (lib.versions.major kl.package.version);
      minor = lib.toInt (lib.versions.minor kl.package.version);
    };
    metric = "idr_kubernetes_worker_version";
    pki = "${kubeletState}/pki";
    client = lib.mapNullable (client: {
      cert = toString client.cert.path;
      key = toString client.certKey.path;
    }) (kl.credentials.api.client or null);
    token = lib.mapNullable (token: toString token.path) (kl.credentials.api.tokenFile or null);
    metrics = versionMetrics;
    passed = versionPassed;
    started = "${versionDirectory}/started";
    holds = "${versionDirectory}/holds";
    # Maintenance replaces the kubelet of a worker that it can drain only once
    # the new version passes. Until then the one that it selected runs on.
    selected =
      if drain.rolling.enable && !drain.staticPods
      then selectedKubelet
      else null;
  });
  # NixOS treats a nonzero ExecMainStatus during auto-restart as a failed
  # switch. A pending probe may need that very switch to release its turn.
  admit = pkgs.writers.writeNu "admit-worker" ''
    def main [unit: string] {
      loop {
        let attempt = ^${pkgs.coreutils}/bin/timeout 180s /run/current-system/sw/bin/idr-kubernetes-drain admit $unit | complete
        if $attempt.stderr != "" { print --stderr --no-newline $attempt.stderr }
        if $attempt.exit_code != 75 { exit $attempt.exit_code }
        print --stderr $"Waiting for worker admission of ($unit)"
        sleep 10sec
      }
    }
  '';
  runtimeUnit = containerd.systemd.unitName;
  kubeletUnit = kubelet.systemd.unitName;
  kubeletPrerequisites = ["${unit}.service" "${namespacesUnit}.service" "${runtimeUnit}.service" rt.imagesReadyUnit];
  cniUnit = cilium.systemd.unitName;
  placement = {
    idr.slice = {
      enable = true;
      inherit (config.idr.slice) name;
    };
    idr.network =
      if physical
      then {placement = "physical";}
      else {join = unit;};
    # NetworkNamespacePath selects the worker's mesh namespace.
    # systemd-analyze only recognizes the explicit isolation flag.
    systemd.service.serviceConfig.PrivateNetwork = lib.mkIf (!physical) (mkDefault true);
  };
  activation = units: {
    wants = units;
    after = units;
    serviceConfig.ExecStartPre = lib.mkBefore (map (u: "${systemdPackage}/bin/systemctl is-active --quiet ${u}") units);
  };
  assignment = {
    inherit id address device physical ipv4;
    instance =
      if lib.isString name
      then name
      else null;
    subnet = top.idr-lib.meshRange mesh;
    cluster =
      if enrolled
      then en.cluster
      else mesh.cluster;
  };
  settings = pkgs.writeText "node.json" (builtins.toJSON (assignment
    // {
      inherit identityFile state kubeletUnit cniUnit;
      inherit (drain) closedCheck;
      inherit (cfg) enrollmentTimeout;
      prepare =
        if enrolled
        then en.prepare
        else [];
      namespace = cilium.idr.cilium.namespacePath;
    }));
  readyCheck = [
    check
    (pkgs.writeText "node-check.json" (builtins.toJSON {
      inherit unit runtimeUnit kubeletUnit cniUnit;
      inherit (net) healthCheck;
      inherit (rt) imagesReadyUnit imageServiceEndpoint;
      inherit (rt.paths) socket;
      inherit (cfg) serviceProbe;
    }))
  ];
  isolated = cfg.isolation == "userNamespace";
  runtimeProgram = lib.getExe (pkgs.callPackage ./runtime {});
  runtimeDirectory = "/run/idr-kubernetes-runtime/${unit}";
  runtimeFile = "${runtimeDirectory}.json";
  namespacesUnit = config.services.namespaces.systemd.unitName;
  kubeletState = kubelet.idr.stateDirectories.default;
  broker = cilium.idr.cilium.broker.worker;
  # systemd nests slices by the dashes of their names.
  sliceParts = lib.splitString "-" config.idr.slice.name;
  podsUnit = "${unit}-pods";
  podsCgroup =
    lib.concatMapStrings (n: "/${lib.concatStringsSep "-" (lib.take n sliceParts)}.slice") (lib.range 1 (lib.length sliceParts))
    + "/${podsUnit}.service";
  podsDrained = pkgs.writers.writeNu "kubernetes-node-pods-drained" {
    makeWrapperArgs = ["--prefix" "PATH" ":" (lib.makeBinPath [systemdPackage])];
  } (builtins.readFile ./pods-drained.nu);
  layouts = [rt.workerLayout kl.workerLayout];
  # Everything that the worker's namespaces are built from. A change needs
  # a drain: the keeper replaces namespaces whose layout differs.
  layout = {
    owned =
      lib.concatMap (l: l.owned) layouts
      ++ map (b: {
        path = b.source;
        mode = 493;
      }) (lib.filter (b: b.create) cfg.binds);
    binds =
      lib.concatMap (l: l.binds) layouts
      ++ map (b: removeAttrs b ["create"] // {source = "${b.source}";}) cfg.binds
      ++ lib.optional isolated {
        inherit (broker) source target;
        readOnly = true;
      };
    views = lib.concatMap (l: l.views) layouts;
    inherit (cfg) deviceNodes;
  };
  runtimeTriggers =
    kl.drainTriggers
    ++ [
      (builtins.toJSON (layout // {inherit (cfg) isolation podSlots;}))
      net.identity
      (builtins.toJSON (assignment
        // {
          inherit (mesh) instanceName;
          storage = config.idr.dataDirs.default.path or null;
        }))
    ];
  runtimeSettings = pkgs.writeText "kubernetes-worker-${unit}.json" (builtins.toJSON (layout
    // {
      inherit unit transport identityFile;
      inherit (cfg) isolation;
      machine = "/etc/idr-kubernetes-ids.json";
      # A budget can change maxPods. Kubelet's start sizes the slots then.
      maxPods =
        if kl.flags ? config-dir
        then null
        else kl.settings.maxPods or 110;
      slots = cfg.podSlots;
      units = [unit "${unit}-ids" namespacesUnit podsUnit runtimeUnit kubeletUnit cniUnit];
      paths =
        cfg.retirementPaths
        # The kubelet's log trees lie outside its state directory.
        ++ map (o: o.path) (lib.filter (o: !lib.hasPrefix "${kubeletState}/" o.path) kl.workerLayout.owned)
        ++ map (b: toString b.source) (lib.filter (b: b.create) cfg.binds);
      devices = "/run/idr-worker-devices/${unit}";
      kubelet = {
        unit = kubeletUnit;
        inherit (kl.paths) root;
        hostRoot = "${kubeletState}/root";
        clientCertificate =
          if kl.credentials.mode == "automatic"
          then "${kl.paths.certDir}/kubelet-client-current.pem"
          else null;
      };
      cri = {
        unit = runtimeUnit;
        inherit (rt.paths) socket;
        cgroup = "/sys/fs/cgroup${podsCgroup}";
      };
      cni = {inherit (net) confDir binDirs;};
      roles = rt.workerLayout.roles // kl.workerLayout.roles;
      kubeletRoot = "${kubeletState}/root";
      initProgram = runtimeProgram;
    }));
  launcher = role: [runtimeProgram "enter" role "${runtimeSettings}" "--"];
  capability = name: [runtimeProgram "check" name "${runtimeSettings}"];
  command = types.addCheck (types.nonEmptyListOf (types.coercedTo types.path (p: "${p}") types.str)) (v: lib.hasPrefix "/" (lib.head v));
in {
  _class = "service";
  imports = [top.self.modules.service.kubernetes-drain];
  # Add the subscription only to a declared peer. A worker without an
  # API peer must still fail the assertion below.
  options.idr.mesh.peers = mkOption {
    type = types.attrsOf (types.submodule ({
      name,
      config,
      ...
    }: {
      config.shared = lib.mkIf (name == apiId && follows config) [kubernetes.nodeAuthorityName];
    }));
  };
  options.idr.kubernetes-node = {
    api = mkOption {
      type = kubernetes.types.api;
      description = "Mesh API endpoint and trust bundle shared by the node clients. Each client has its own credential.";
    };
    clientCAFile = mkOption {
      type = types.path;
      description = "Public CA bundle for callers of the kubelet HTTPS server.";
    };
    issuers = mkOption {
      type = types.nullOr kubernetes.types.issuers;
      default = null;
      description = "The bundles of the authorities that the cluster deploys for kubelet certificates, which a worker with automatic credentials needs. A certificate whose authority they do not contain is replaced by a new enrollment.";
    };
    enrollmentTimeout = mkOption {
      type = types.ints.positive;
      default = 210;
      description = "Seconds to retry enrollment during a switch and separately to wait for the first Cilium agent token. Allow for elected bootstrap and deployment skew.";
    };
    transport.mesh = mkOption {
      type = types.nullOr (types.submodule {
        options.pools = mkOption {
          type = types.listOf options.idr.mesh.id.type;
          default = [];
          description = "Mesh peer IDs whose workers may send Pod traffic to this worker's Cilium tunnel port. Include this worker's own pool for traffic within it.";
        };
        options.ipv4 = mkOption {
          type = types.nullOr (types.addCheck types.str (ip: isIPv4 ip && builtins.match "(0|127|169[.]254|22[4-9]|2[345][0-9])[.].*" ip == null));
          default = null;
          description = "Static cluster-unique local IPv4 of a worker without enrollment. An enrolled worker gets its address from the registrar's ipv4Pool. Without IPv4, Pods reach neither the API nor webhooks through the API network.";
        };
      });
      default = null;
      description = "Tunnel Pod traffic to worker peers over the IPv6 mesh.";
    };
    transport.physical = mkOption {
      type = types.nullOr (types.submodule {
        options.interface = mkOption {
          type = types.strMatching "[a-zA-Z0-9_][a-zA-Z0-9_.-]{0,14}";
          description = "Private fabric interface with one usable IPv4 address in the physical namespace.";
        };
      });
      default = null;
      description = "Tunnel IPv4 Pod traffic over a private physical network, keeping management on the mesh.";
    };
    isolation = mkOption {
      type = types.enum ["userNamespace" "host"];
      default = "userNamespace";
      description = ''
        Run kubelet, containerd and their shims as root of a user namespace of
        the worker's own, with its own mount and PID namespaces, or as host
        root. Pods get user namespaces of their own in both modes.
      '';
    };
    podSlots = mkOption {
      type = types.ints.between 1 32767;
      default = import ./default-pod-slots.nix;
      description = ''
        Pod user namespaces, of 65,536 IDs each, to reserve on the machine for
        this worker, and the upper limit of its effective maxPods. The
        reservation only grows until the worker is retired.
      '';
    };
    runtimeFile = mkOption {
      type = types.externalPath;
      readOnly = true;
      default = runtimeFile;
      defaultText = lib.literalExpression ''"/run/idr-kubernetes-runtime/''${unit}.json"'';
      description = "Machine-local version 1 description of the running worker runtime, for host services. Absent while the worker's namespaces do not exist.";
    };
    namespacesUnit = mkOption {
      type = types.str;
      readOnly = true;
      default = namespacesUnit;
      defaultText = lib.literalMD "The worker unit name followed by `-namespaces`.";
      description = "Unit that creates the worker's namespaces and watches their init. A restart of the unit keeps a running init with its Pods. Host services that act inside the namespaces order after it, and follow the description's generation and the init's life, not the unit's state.";
    };
    binds = mkOption {
      type = types.listOf (types.submodule {
        options = {
          source = mkOption {
            type = types.path;
            description = "Host path to attach.";
          };
          target = mkOption {
            type = types.externalPath;
            description = "Path in the worker.";
          };
          recursive = mkOption {
            type = types.bool;
            default = true;
            description = "Include the mounts below the source.";
          };
          readOnly = mkOption {
            type = types.bool;
            default = false;
            description = "Refuse writes through this path.";
          };
          shared = mkOption {
            type = types.bool;
            default = false;
            description = "Let the worker's Pods pass mounts below the target on to each other, as Bidirectional mount propagation needs. They never reach the host or another worker.";
          };
          create = mkOption {
            type = types.bool;
            default = false;
            description = "Create the source as a directory of the worker's root.";
          };
        };
      });
      default = [];
      description = ''
        Host paths that kubelet, containerd and their Pods see in a worker with
        a user namespace, where the runtime's own shared mounts do not apply.
        Mounts the host makes below a source reach the worker; mounts made in
        the worker stay there. Changing the list needs a drain.
      '';
    };
    deviceNodes = mkOption {
      type = types.listOf types.str;
      default = [];
      internal = true;
      description = "Names of the device nodes that host units place in the worker's device directory. A change drains and recreates the worker.";
    };
    retirementPaths = mkOption {
      type = types.listOf types.str;
      internal = true;
      default = [state kubeletState rt.paths.root];
      defaultText = lib.literalMD "The persistent state of the worker, kubelet and containerd.";
      description = "Where the worker's data lives across reboots. Retirement of its IDs checks these paths.";
    };
    capabilityChecks = mkOption {
      type = types.attrsOf (types.listOf types.str);
      readOnly = true;
      default = lib.genAttrs (import ../kubernetes-drain/worker-capabilities.nix) capability;
      defaultText = lib.literalMD "Checks of the live worker runtime by capability name.";
      description = "Host commands that print a capability label value of the running worker: exit 0 with the value, 1 when not capable, 75 while it cannot tell yet.";
    };
    probeOnJoin = lib.mkEnableOption "gating first registration with a NoSchedule taint until the maintenance controller accepts the Service probe";
    serviceProbe = mkOption {
      type = command;
      description = "Probe a known ClusterIP in the worker namespace and slice. Return 0 when ready, 75 when still waiting, and any other nonzero status for errors. It is ended after 60 seconds, which counts as an error.";
    };
    identityFile = mkOption {
      type = types.externalPath;
      readOnly = true;
      description = "Private runtime file containing the authorized Node name and ordered transport addresses.";
    };
    readyCheck = mkOption {
      type = command;
      readOnly = true;
      description = "Host command checking the running worker, images, CRI, agent and Service routing.";
    };
  };

  config = lib.mkMerge [
    (lib.mkIf (tunnelPools != []) {
      assertions = [
        {
          assertion = lib.all (pool: let
            peer = mesh.peers.${pool} or null;
          in
            peer != null && !peer.link && (peer.etcd == null || peer.etcd == mesh.cluster))
          tunnelPools;
          message = "List only WireGuard peers in the same mesh in transport.mesh.pools of worker ${unit}.";
        }
        {
          assertion = (tunnel.routing-mode or null) == "tunnel" && lib.elem (tunnel.tunnel-protocol or null) ["vxlan" "geneve"] && types.port.check tunnelPort;
          message = "Worker ${unit} needs VXLAN or Geneve with a valid Cilium tunnel port to accept traffic from transport.mesh.pools.";
        }
      ];
      # Cilium can leave tunnel packets untracked. Peer inbound rules
      # match the original port in connection tracking and miss those.
      idr.mesh.firewall.input = lib.mkAfter (lib.concatMapStringsSep "\n" (pool: let
        source = top.idr-lib.meshRange {
          inherit (mesh) ipv6Prefix;
          id = pool;
        };
      in ''iifname "idr-mesh" ip6 saddr ${source} udp dport ${toString tunnelPort} accept'')
      tunnelPools);
    })
    {
      assertions = [
        {
          assertion = mesh.enable && !mesh.singleton.enable && name != null && (!lib.isString name || builtins.stringLength name <= 45);
          message = "Kubernetes worker ${unit} needs a named mesh instance. Use a label of at most 45 characters or instanceName.generate with enrollment.";
        }
        {
          assertion = !mesh.healthChecked;
          message = "Kubernetes worker ${unit} prepares a mesh namespace with a oneshot. Set rolling in idr.kubernetes-drain and probe the application through serviceProbe.";
        }
        {
          assertion = (cfg.transport.mesh != null) != physical;
          message = "Kubernetes worker ${unit} needs exactly one of transport.mesh or transport.physical.";
        }
        {
          assertion =
            if enrolled
            then address == null
            else lib.isString name;
          message = "Generated worker names need kubernetes-enrollment. Let the registrar allocate the IPv4 address of enrolled mesh workers.";
        }
        {
          assertion = authority != null && port <= 65535 && mesh.peers ? ${apiId} && kubernetes.apiSecrets cfg.api == [];
          message = "Kubernetes worker ${unit} needs a mesh DNS API URL of a declared peer and no shared API credentials. Give the two clients separate credentials.";
        }
        {
          assertion = (rt.settings.plugins."io.containerd.server.v1.grpc-tcp".address or "") == "";
          message = "Worker ${unit} must own its runtime exclusively to drain it. Remove containerd TCP access.";
        }
        {
          assertion = !lib.any (k: kl.flags ? ${k}) ["address" "port" "enable-server" "cloud-provider"] && types.port.check (kl.settings.port or 10250);
          message = "Choose a valid kubelet HTTPS port through settings.port. The worker manages its own listener and Node addresses.";
        }
        {
          assertion = (kl.settings.userNamespaces.idsPerPod or 65536) == 65536;
          message = "Worker ${unit} reserves 65536 IDs for each Pod. Omit userNamespaces.idsPerPod from the kubelet settings.";
        }
        {
          assertion = !(kl.flags ? anonymous-auth || kl.flags ? authorization-mode);
          message = "Worker ${unit} disables anonymous kubelet access and requires Webhook authorization. Omit flags.anonymous-auth and flags.authorization-mode.";
        }
        {
          assertion = (cfg.probeOnJoin || (enrolled && lib.isAttrs name)) -> registers;
          message = "Worker ${unit} needs kubelet registration for generated names and probeOnJoin. Enable registerNode and omit conflicting register-node flags.";
        }
      ];
      idr.kubernetes-node = {inherit identityFile readyCheck;};
      idr.kubernetes-drain = {
        inherit identityFile readyCheck runtimeUnit kubeletUnit cniUnit;
        managementUnit = unit;
        capabilities = cfg.capabilityChecks;
        runtimeSocket = rt.paths.socket;
        cniLifetime = net.lifetime;
        rolling.kubelet = kl.program;
        versionCheck = {
          unit = "${unit}-version.service";
          passed = versionPassed;
        };
      };
      idr.slice.enable = true;
      # runc cannot filter a container's devices in a user namespace. Modules
      # that give the worker devices grant them on its slice.
      idr.slice.settings.DevicePolicy = lib.mkIf isolated (mkDefault "closed");
      idr.stateDirectories.default = state;
      idr.preset.enable = false;
      idr.network = {
        confine = !physical;
        keepCapabilities.service = lib.optional (!physical && enrolled) "CAP_NET_ADMIN";
        restartOnAddressChange = !physical;
        ipv4.address = lib.mkIf (!physical && !enrolled && address != null) address;
        links.physical.proxies = lib.mkIf (physical && authority != null) {
          api = {
            listenOnPeer = true;
            host = lib.head authority;
            inherit port;
          };
          kubelet = {
            listen = "[::]:${kubeletPort}";
            target = "127.0.0.1:${kubeletPort}";
          };
        };
      };

      # Holds the first start of kubelet after a boot, and the change of a
      # running one to a newer minor version.
      idr.mesh.units = ["version"];
      idr.mesh.dependencies = [apiId];
      systemd.services.version = {
        description = "Hold kubelet of ${unit} until the API servers run its version";
        after = ["${unit}.service"];
        unitConfig.RequiresMountsFor = [kubeletState];
        serviceConfig = top.idr-lib.hardening.service {
          Type = "exec";
          RemainAfterExit = true;
          DynamicUser = false;
          User = "root";
          # The worker's root owns the kubelet's keys in a user namespace.
          CapabilityBoundingSet = ["CAP_DAC_READ_SEARCH"];
          RuntimeDirectory = lib.removePrefix "/run/" versionDirectory;
          RuntimeDirectoryPreserve = true;
          ExecStart = "${gate} ${versionSettings}";
          Restart = "on-failure";
          RestartSec = "10s";
        };
      };
      idr.telemetry = {
        metrics.version = {
          format = "prometheus";
          file = versionMetrics;
        };
        alerts.idr-kubernetes-worker.rules = lib.mapAttrsRecursive (_: lib.mkDefault) {
          IdrKubernetesWorkerVersionHeld = {
            expr = "idr_kubernetes_worker_version_waiting_seconds{${own},running_version=\"\"} > 3600";
            annotations.summary = "Kubelet {{ $labels.client_version }} of {{ $labels.source }} on {{ $labels.machine }} has waited {{ $value | humanizeDuration }} for the API servers ({{ $labels.reason }} {{ $labels.server }} {{ $labels.server_version }}). This worker runs no Pods until every listed server answers within the supported version range.";
          };
          IdrKubernetesWorkerVersionPending = {
            expr = "idr_kubernetes_worker_version_waiting_seconds{${own},running_version!=\"\"} > 86400";
            annotations.summary = "Kubelet {{ $labels.client_version }} of {{ $labels.source }} on {{ $labels.machine }} has waited {{ $value | humanizeDuration }} for the API servers ({{ $labels.reason }} {{ $labels.server }} {{ $labels.server_version }}). Kubelet {{ $labels.running_version }} runs on until every listed server answers with the new version. Deploy the control plane.";
          };
        };
      };

      process.argv = [identity settings];
      systemd.service = {
        description = "Prepare Kubernetes worker ${unit}";
        serviceConfig = hardening.network {
          Type = "oneshot";
          DynamicUser = false;
          # The mesh assignment installs its own IPv4 address. A physical
          # worker reads its address from a different network namespace.
          CapabilityBoundingSet = lib.mkBefore ([""]
            ++ lib.optional (!physical && enrolled && ipv4) "CAP_NET_ADMIN"
            ++ lib.optionals physical ["CAP_SYS_ADMIN" "CAP_SYS_PTRACE"]);
          RestrictNamespaces =
            if physical
            then "net"
            else true;
          # Change group only to the kubelet's own credentials group.
          SupplementaryGroups = lib.optional enrolled (top.idr-lib.secretGroup kubeletUnit);
          SystemCallFilter = hardening.systemCallFilter ++ lib.optional enrolled "@chown";
          # Allow the last registrar exchange and serving CSR to finish.
          TimeoutStartSec =
            if enrolled
            then cfg.enrollmentTimeout + 90
            else 180;
          RemainAfterExit = true;
          Restart = "on-failure";
          RestartSec = "5s";
          User = "root";
          UMask = "0077";
          StateDirectory = directory;
          # Kubelet reaches its enrollment credentials through their group.
          StateDirectoryMode = "0711";
          RuntimeDirectory = directory;
          RuntimeDirectoryMode = "0700";
          RuntimeDirectoryPreserve = "yes";
        };
      };
      services.containerd = {
        imports = [placement top.self.modules.service.containerd top.self.modules.service.containerd-images];
        idr.containerd = {
          cri.enable = true;
          admissionCheck = drain.closedCheck;
          settings.plugins."io.containerd.cri.v1.runtime".cni = {
            bin_dirs = net.binDirs;
            conf_dir = net.confDir;
          };
          # An unknown registry must never fall through to containerd's
          # built-in resolver on a physical worker.
          allowUndeclaredRegistries = mkDefault false;
        };
        # An isolated worker sees the runtime's directories and the CNI broker
        # through its own mount namespace, never the agent's API socket.
        idr.sharedMounts = lib.mkIf (!isolated) (kl.runtimeMounts // {${net.sharedMount}.target = "/run/cilium";});
        idr.containerd.isolation = lib.mkIf isolated {
          inherit launcher;
          cgroup = "/sys/fs/cgroup${podsCgroup}";
        };
        # Host network Pods see their Node's name as hostname, not the machine's.
        idr.containerd.nodeNameFile = identityFile;
        systemd.service = {
          requires = ["${namespacesUnit}.service"] ++ lib.optional isolated "${podsUnit}.service";
          after = ["${namespacesUnit}.service"] ++ lib.optional isolated "${podsUnit}.service";
          partOf = ["${namespacesUnit}.service"];
          serviceConfig.ExecStopPost = lib.mkIf isolated (lib.mkBefore ["${runtimeProgram} finish ${runtimeSettings}"]);
        };
        # On the host, its state directory is the runtime's root, which
        # systemd would hand to host root with everything in it. So it starts
        # only once the keeper has emptied it for a new isolation.
        systemd.services = lib.mkIf rt.nixSnapshotter.enable {
          nix-snapshotter = {
            wants = ["${namespacesUnit}.service"];
            requires = lib.optional (!isolated) "${namespacesUnit}.service";
            after = ["${namespacesUnit}.service"];
            serviceConfig.ReadWritePaths = lib.mkIf isolated ["-${dirOf runtimeDirectory}"];
          };
        };
        # The keeper replaces namespaces whose layout changed, which ends every
        # Pod. Its own unit cannot be guarded: the init always remains in its
        # cgroup. A changed layout drains the runtime instead.
        idr.drain.triggers = runtimeTriggers;
      };
      services.kubelet = {
        imports = [placement top.self.modules.service.kubelet];
        # The keeper prepares root/ in both modes. systemd would hand it to host
        # root with everything in it, and the keeper could not tell that the
        # isolation changed.
        systemd.services.storage.serviceConfig.StateDirectory = lib.mkForce (lib.removePrefix "/var/lib/" kubeletState);
        systemd.service = lib.mkMerge [
          (activation kubeletPrerequisites)
          {
            partOf = ["${namespacesUnit}.service"];
            # New slots clone these mounts from the launcher's view. At
            # ExecCondition time the runtime may still be starting.
            serviceConfig.ReadWritePaths =
              lib.mkIf isolated
              (map (v: "-${v.source}") (lib.filter (v: v.writable) rt.workerLayout.views));
          }
        ];
        idr.kubelet = {
          inherit identityFile;
          declaredAuthorities =
            lib.mkIf (mesh.peers ? ${apiId} && follows mesh.peers.${apiId})
            "${mesh.sharedDirectory}/values/${apiId}/${kubernetes.nodeAuthorityName}.json";
          selectedFile = selectedKubelet;
          podRanges = {
            directory = runtimeDirectory;
            expose = [runtimeProgram "expose" "${runtimeSettings}"];
            launcher =
              if isolated
              then launcher "kubelet"
              else null;
            cgroupRoot =
              if isolated
              then podsCgroup
              else null;
          };
          maxPodsLimit = cfg.podSlots;
          credentials = {
            inherit api;
            inherit (cfg) clientCAFile;
            issuers = lib.mkIf (cfg.issuers != null) cfg.issuers;
          };
          flags.config-dir = lib.mkIf (drain.rolling.bundle != null) "${drain.current}/budget";
          budgetSource = lib.mkIf (drain.rolling.bundle != null) "${drain.rolling.bundle}/budget";
          settings = {
            containerRuntimeEndpoint = "unix://${rt.paths.socket}";
            inherit (rt) imageServiceEndpoint;
            enableServer = true;
            address =
              if physical
              then "127.0.0.1"
              else "::";
            authentication.anonymous.enabled = false;
            authorization.mode = "Webhook";
            # cAdvisor's recursive scan fails kubelet startup on a private
            # cgroup of another worker. Query this worker's CRI instead.
            featureGates = lib.mkIf isolated {PodAndContainerStatsFromCRI = mkDefault true;};
            # Worker root cannot create the FlexVolume directory under /usr.
            volumePluginDir = lib.mkIf isolated (mkDefault "${pkgs.emptyDirectory}");
            failSwapOn = mkDefault false;
          };
        };
      };
      services.cilium = {
        imports = [placement top.self.modules.service.cilium-agent];
        systemd.service = activation ["${unit}.service"];
        idr.cilium = {
          inherit api identityFile;
          drainCheck = drain.runtimeDrainedCheck;
          broker = {
            enable = isolated;
            registration = runtimeFile;
          };
          settings = {
            enable-ipv4 =
              if enrolled && !physical
              then mkDefault true
              else ipv4;
            enable-ipv6 = !physical;
            k8s-require-ipv4-pod-cidr = mkDefault ipv4;
            k8s-require-ipv6-pod-cidr = mkDefault (!physical);
            devices = mkDefault device;
            direct-routing-device = mkDefault device;
            routing-mode = mkDefault "tunnel";
            tunnel-protocol = mkDefault "vxlan";
            underlay-protocol = mkDefault (
              if physical
              then "ipv4"
              else "ipv6"
            );
            kube-proxy-replacement = mkDefault true;
            enable-bpf-masquerade = lib.mkIf (!physical) (mkDefault true);
          };
        };
      };
    }
    (lib.mkIf cfg.probeOnJoin {
      assertions = [
        {
          assertion = drain.rolling.enable;
          message = "Worker ${unit} needs a configured drain authority with rolling.enable for probeOnJoin.";
        }
        {
          assertion =
            !(kl.flags ? register-with-taints)
            && lib.filter (t: (t.key or null) == startupTaint.key) kl.settings.registerWithTaints == [startupTaint];
          message = "Set additional taints in kubelet settings.registerWithTaints and leave ${startupTaint.key} to worker ${unit}.";
        }
      ];
      services.kubelet.idr.kubelet.settings.registerWithTaints = lib.mkAfter [startupTaint];
      systemd.services.admit = {
        description = "Admit worker ${unit} after its initial Service probe";
        wantedBy = ["multi-user.target"];
        after = ["${kubeletUnit}.service" "${cniUnit}.service"];
        unitConfig.StartLimitIntervalSec = 0;
        serviceConfig =
          (import ../kubernetes-drain/worker-service.nix top).local
          // {
            Type = "exec";
            RemainAfterExit = true;
            ExecStart = "${admit} ${unit}";
            Restart = "on-failure";
            RestartSec = "10s";
          };
      };
    })
    (lib.optionalAttrs enrolled {
      idr.kubernetes-enrollment = {
        inherit identityFile transport api ipv4;
        kubeletGroup = top.idr-lib.secretGroup kubeletUnit;
        agent = true;
        servingIssuers =
          if kl.credentials.issuers == null
          then null
          else "/run/${kubeletUnit}-trust/serving.pem";
      };
      systemd.services.enrollment = {
        wants = ["${kubeletUnit}-trust.service"];
        after = ["${kubeletUnit}-trust.service"];
      };
      idr.kubernetes-drain.enrollment = {inherit (en) bindingFile signDrain;};
      services.kubelet.idr.kubelet.credentials = {
        mode = "automatic";
        api.tokenFile = en.bootstrapToken;
        serving = en.serving;
      };
      # The token depends on kubelet registration, so wait after the
      # parent. A failed ExecStartPre alone leaves ExecMainStatus zero
      # while the agent restarts and can escape the switch's failure check.
      systemd.service.wants = ["${unit}-agent-token.service"];
      systemd.services.agent-token = {
        description = "Wait for the first Cilium agent token for ${unit}";
        # Exclude offline image imports from the token deadline. Order
        # only, since recovery can intentionally skip kubelet via its gate.
        after = kubeletPrerequisites ++ ["${kubeletUnit}.service"];
        before = ["${cniUnit}.service"];
        unitConfig.StopWhenUnneeded = true;
        serviceConfig = hardening.service {
          Type = "oneshot";
          User = "root";
          DynamicUser = false;
          PrivateNetwork = true;
          RestrictAddressFamilies = ["AF_UNIX"];
          RemainAfterExit = true;
          Restart = "on-failure";
          RestartSec = "5s";
          TimeoutStartSec = cfg.enrollmentTimeout + 10;
          ExecStartPre = "${systemdPackage}/bin/systemctl is-active --quiet ${unit}.service";
          ExecStart = [
            (lib.escapeShellArgs [identity "agent" (toString cfg.enrollmentTimeout) en.agentToken.path])
            (lib.escapeShellArgs en.agentReady)
          ];
        };
      };
      services.cilium = {
        idr.cilium.api.tokenFile = en.agentToken;
        systemd.service.serviceConfig.ExecStartPre = lib.mkBefore [(lib.escapeShellArgs en.agentReady)];
      };
    })
    {
      assertions = [
        {
          assertion = !isolated || (containerd.idr.sharedMounts == {} && kubelet.idr.sharedMounts == {});
          message = "Kubernetes worker ${unit} runs kubelet and containerd in a mount namespace of its own, where idr.sharedMounts do not apply. Use idr.kubernetes-node.binds.";
        }
        {
          assertion = !isolated || (broker.target == net.confDir || lib.hasPrefix "${broker.target}/" net.confDir);
          message = "Kubernetes worker ${unit} reads its CNI configuration through the broker's directory ${broker.target}.";
        }
        {
          assertion = let
            targets = map (b: b.target) layout.binds;
            within = parent: path: path == parent || lib.hasPrefix "${parent}/" path;
          in
            lib.allUnique targets && !lib.any (b: lib.any (parent: within parent b.target) ["/dev" "/proc" "/sys" "/nix" "/run/idr-worker" "/run/idr-kubernetes-runtime"]) cfg.binds;
          message = "Kubernetes worker ${unit}: give each entry of binds a target of its own outside the paths that the worker's runtime manages.";
        }
      ];
      # Reserves the worker's host IDs before anything of it starts, and
      # prepares the host directory for its private device nodes.
      systemd.services.ids = {
        description = "Reserve host IDs for Kubernetes worker ${unit}";
        before = ["${unit}.service"];
        wantedBy = ["${unit}.service"];
        unitConfig.RequiresMountsFor = ["/var/lib/idr-kubernetes-ids"];
        path = [systemdPackage];
        # reserve mounts the tmpfs that host device services populate.
        serviceConfig = hardening.hostMounts {
          Type = "oneshot";
          RemainAfterExit = true;
          User = "root";
          CapabilityBoundingSet = ["CAP_SYS_ADMIN"];
          RestrictNamespaces = true;
          RestrictAddressFamilies = ["none"];
          SystemCallFilter = ["@system-service" "mount" "~@privileged" "~@keyring" "~@memlock" "~@resources" "~@setuid"];
          ExecStart = "${runtimeProgram} reserve ${runtimeSettings}";
        };
      };
      # The cgroup of containerd, its shims and the Pods. systemd starts every
      # process of a unit in the unit's own cgroup, which the kernel refuses
      # while it passes controllers to Pods, so containerd's unit cannot hold
      # them. The holder keeps the cgroup, which systemd removes from a unit
      # without processes. Stopping the unit ends every Pod at once: only a
      # removal of the worker does.
      systemd.services.pods = {
        enable = isolated;
        description = "Pods of Kubernetes worker ${unit}";
        restartIfChanged = false;
        stopIfChanged = false;
        serviceConfig = hardening.service {
          Type = "exec";
          # The launcher hands the cgroup to the worker's root. A user here
          # would get it first.
          User = "root";
          DynamicUser = false;
          PrivateUsers = true;
          ProcSubset = "pid";
          # A network namespace change would require draining live Pods.
          # The holder itself needs no sockets.
          RestrictAddressFamilies = ["none"];
          # A device policy on the unit would also restrict the Pods.
          # Hide /dev from the holder in its own mount namespace instead.
          DevicePolicy = "auto";
          PrivateDevices = false;
          InaccessiblePaths = ["/dev"];
          TemporaryFileSystem = [];
          # systemd moves the holder into its subgroup during startup.
          ProtectControlGroups = "private";
          Delegate = true;
          DelegateSubgroup = "holder";
          # systemd also sees containerd's notifications in its cgroup.
          # Only accept messages from this unit's own main process.
          NotifyAccess = "main";
          TasksMax = "infinity";
          OOMScoreAdjust = -1000;
          ExecStart = "${pkgs.coreutils}/bin/sleep infinity";
        };
      };
      # containerd's guard only checks while the daemon runs. Shims and Pods
      # can outlive it here.
      idr.drain.units = lib.mkIf isolated {
        pods = {
          inherit (containerd.idr.drain) triggers;
          check = [podsDrained "/sys/fs/cgroup${podsCgroup}" "${runtimeUnit}.service"];
        };
      };
      services.namespaces = {
        imports = [placement];
        # The keeper creates namespaces and mounts, and sizes Pod slots.
        idr.preset.enable = false;
        idr.network.confine = false;
        process.argv = [
          runtimeProgram
          (
            if isolated
            then "namespaces"
            else "host"
          )
          "${runtimeSettings}"
        ];
        # The keeper needs the authorized Node name from the worker unit.
        systemd.service = lib.mkMerge [
          (activation ["${unit}.service"])
          {
            description = "Namespaces of Kubernetes worker ${unit}";
            requires = ["${unit}-ids.service"] ++ lib.optional isolated broker.unit;
            after = ["${unit}-ids.service"] ++ lib.optional isolated broker.unit;
            unitConfig = {
              StartLimitIntervalSec = 0;
              RequiresMountsFor = [kubeletState rt.paths.root];
            };
            # The init inherits this mount view. Host ID maps, file
            # capabilities and set-ID modes must survive an isolation change.
            serviceConfig = hardening.hostMounts (
              {
                # An explicit User=root makes systemd filter setuid calls
                # needed to install the worker's UID and GID maps.
                CapabilityBoundingSet = [
                  "CAP_CHOWN"
                  "CAP_DAC_OVERRIDE"
                  "CAP_FOWNER"
                  "CAP_FSETID"
                  "CAP_KILL"
                  "CAP_SETFCAP"
                  "CAP_SETGID"
                  "CAP_SETUID"
                  "CAP_SYS_ADMIN"
                  "CAP_SYS_CHROOT"
                  "CAP_SYS_PTRACE"
                ];
                RestrictSUIDSGID = false;
                RestrictAddressFamilies = ["AF_UNIX"];
                RestrictNamespaces = "mnt user uts ipc pid";
                SystemCallFilter = ["@system-service" "@mount" "sethostname" "~@keyring" "~@memlock" "~@resources" "~pivot_root" "~userfaultfd"];
                TimeoutStartSec = 300;
                Restart = "on-failure";
                RestartSec = "5s";
              }
              // (
                if isolated
                then {
                  # The init of the worker's PID namespace survives a stop of the
                  # keeper while Pods run, and the next keeper adopts it. An idle
                  # worker's namespaces end with the keeper.
                  Type = "notify";
                  NotifyAccess = "main";
                  KillMode = "process";
                  TimeoutStopSec = 120;
                }
                else {
                  Type = "oneshot";
                  RemainAfterExit = true;
                  ExecStop = "${runtimeProgram} stop ${runtimeSettings}";
                }
              )
            );
          }
        ];
      };
    }
  ];
}
