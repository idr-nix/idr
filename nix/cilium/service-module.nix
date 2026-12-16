top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkOption types;
  inherit (top.idr-lib) hardening isSecret kubernetes;
  system = systemdPackage.stdenv.hostPlatform.system;
  pkgs = top.inputs.nixpkgs.legacyPackages.${system};
  unit = config.systemd.unitName;
  cfg = config.idr.cilium;
  inherit (cfg) api package;
  settings = lib.filterAttrs (_: v: v != null) cfg.settings;
  slice = config.idr.slice.name;
  # The host client also opens the socket. Keep its pathname below sun_path.
  base =
    "/run/idr-cilium/"
    + (
      if builtins.stringLength unit <= 75 && !(lib.hasPrefix "long-" unit)
      then unit
      else "long-${top.idr-lib.shortHash 32 unit}"
    );
  root = "${base}/root";
  run = "${base}/run";
  cni = {
    binDirs =
      [
        (
          if cfg.broker.enable
          then "${cfg.broker.worker.target}/bin"
          else "${package}/opt/cni/bin"
        )
        "${pkgs.cni-plugins}/bin"
      ]
      ++ cfg.extraBinDirs;
    confDir = "/run/cilium/cni";
    sharedMount = "cilium-${unit}";
    inherit lifetime;
    identity = top.idr-lib.shortHash 32 identity;
    healthCheck = ["${package}/usr/bin/cilium-dbg" "-H" "unix://${run}/cilium.sock" "status" "--brief"];
  };
  managed = {
    k8s-kubeconfig-path = "/kubeconfig";
    bpf-root = "/sys/fs/bpf";
    cgroup-root = "/cgroup";
    state-dir = "/var/run/cilium";
    socket-path = "/var/run/cilium/cilium.sock";
    write-cni-conf-when-ready = "${cni.confDir}/05-cilium.conflist";
  };
  chain = pkgs.writeText "cilium-chain.conflist" (builtins.toJSON {
    cniVersion = "1.0.0";
    name = "cilium";
    plugins =
      [
        {
          type = "cilium-cni";
          enable-debug = false;
          log-file = "/var/run/cilium/cilium-cni.log";
        }
      ]
      ++ cfg.chainedPlugins;
  });
  chains = cfg.chainedPlugins != [];
  hostNetwork = lib.elem config.idr.network.namespace ["root" "physical"];
  defaults =
    {
      ipam = "kubernetes";
      identity-allocation-mode = "crd";
      enable-health-checking = false;
      enable-endpoint-health-checking = false;
      enable-l7-proxy = false;
      # A NodePort can forward at TC before the namespace input firewall.
      # Health servers bind independently of the NodePort address filter.
      nodeport-addresses = "127.0.0.1/32,::1/128";
      enable-health-check-nodeport = false;
      k8s-namespace = "kube-system";
    }
    // lib.optionalAttrs hostNetwork {
      # Preserve the uplink's existing forwarding policy unless the role
      # explicitly chooses to let Cilium manage or bypass it.
      enable-ipv4-masquerade = false;
      enable-ipv6-masquerade = false;
      enable-host-legacy-routing = true;
      install-iptables-rules = false;
      routing-mode = "native";
    };
  values = defaults // settings // managed // lib.optionalAttrs chains {read-cni-conf = "/chain.conflist";};
  conflicts = lib.intersectLists (lib.attrNames settings) (lib.attrNames managed ++ ["config" "config-dir" "k8s-api-server-urls" "procfs"]);
  # Interpret guards only on unambiguous values. The agent also accepts
  # integer and mixed-case string spellings of booleans in a config dir.
  flag = name: settings.${name} or false;
  disabled = value: lib.elem value [false 0] || (lib.isString value && lib.elem (lib.toLower (lib.trim value)) ["0" "false" "f"]);
  affirmative = value: lib.elem value [true 1] || (lib.isString value && lib.elem (lib.trim value) ["true" "TRUE" "True" "1" "t" "T"]);
  replacement = flag "kube-proxy-replacement";
  # InitKubeProxyReplacementOptions enables termination even when the
  # flag is false, including when only annotated Services use DSR.
  text = name: fallback: lib.trim (render name (settings.${name} or fallback));
  usesDSR = lib.elem (text "bpf-lb-mode" "snat") ["dsr" "hybrid"] || !disabled (flag "bpf-lb-mode-annotation");
  ipip =
    !disabled (flag "enable-ipip-termination")
    || (replacement == true && usesDSR && text "bpf-lb-dsr-dispatch" "opt" == "ipip");
  needsRetirement = ipip || !disabled (flag "enable-ipsec");
  needsPrivate = needsRetirement || !disabled (flag "enable-l7-proxy");
  devices = settings.devices or "";
  enabled = family: !disabled (settings."enable-${family}" or true);
  underlay = settings.underlay-protocol or "auto";
  # IDR can derive these addresses only after it knows the units, including
  # the secret targets. Neither setting accepts a file.
  addresses = ["ipv4-node" "ipv6-node"];
  families = lib.filter enabled ["ipv4" "ipv6"];
  staticIPs = lib.filterAttrs (_: ip: ip != "auto") (lib.genAttrs families (family: text "${family}-node" "auto"));
  secretSettings = lib.filterAttrs (_: isSecret) (removeAttrs cfg.settings addresses);
  token = api.tokenFile or null;
  secrets = kubernetes.apiSecrets api ++ lib.attrValues secretSettings;
  # client-go reads tokenFile again on subsequent requests. Rebinding a
  # client certificate, key or setting file needs a new mount namespace.
  targets = lib.unique (map (s: s.restartTarget) (kubernetes.leafSecrets api.client ++ lib.attrValues secretSettings));
  kubeconfig = kubernetes.kubeconfigFile pkgs (api
    // {
      caFile = "/auth/ca";
      client =
        if api.client == null
        then null
        else {
          cert.path = "/auth/cert";
          certKey.path = "/auth/key";
        };
      tokenFile =
        if token == null
        then null
        else {path = "/auth/agent-token/${baseNameOf token.path}";};
    });
  render = name: value:
    if isSecret value
    then "/auth/setting-${name}"
    else if lib.isBool value
    then lib.boolToString value
    else toString value;
  # The metrics address is independent of the datapath's identity.
  agentSettings = lib.mapAttrs render (lib.optionalAttrs config.idr.telemetry.collecting {prometheus-serve-addr = "127.0.0.1:${toString cfg.metricsPort}";} // values);
  metricsPort = let
    match = builtins.match ".*:([0-9]+)" (agentSettings.prometheus-serve-addr or "");
  in
    if match == null
    then 0
    else lib.toIntBase10 (lib.head match);
  file = pkgs.writeText "cilium-config.json" (builtins.toJSON {
    settings = agentSettings;
    inherit (cfg) nodeName;
    inherit (api) server;
    identityFile =
      if cfg.identityFile == null
      then null
      else toString cfg.identityFile;
    tokenFile =
      if token == null
      then null
      else toString token.path;
    inherit families staticIPs;
  });
  # The network computes addresses from the set of units. No unit name
  # may depend on this identity, which can include those addresses.
  identity = builtins.toJSON ({
      inherit (cfg) nodeName namespacePath;
      inherit (cfg) identityFile;
      inherit (api) server;
      inherit (config.idr.network) namespace;
      inherit slice;
      network = lib.filterAttrs (name: _:
        lib.elem name [
          "cluster-id"
          "cluster-name"
          "devices"
          "direct-routing-device"
          "datapath-mode"
          "enable-tcx"
          "enable-ipsec"
          "enable-ipip-termination"
          "enable-l7-proxy"
          "force-device-detection"
          "ipv4-node"
          "ipv6-node"
          "ipam"
          "identity-allocation-mode"
          "routing-mode"
          "tunnel-protocol"
          "underlay-protocol"
          "enable-ipv4"
          "enable-ipv6"
          "kube-proxy-replacement"
          "cni-chaining-mode"
        ])
      (values // lib.optionalAttrs ipip {enable-ipip-termination = true;});
    }
    // lib.optionalAttrs chains {chained = cfg.chainedPlugins;});
  owner = "datapath";
  lifetime = "${unit}-${owner}.service";
  script = name:
    pkgs.writers.writeNu "cilium-${name}" {
      makeWrapperArgs = ["--prefix" "PATH" ":" (lib.makeBinPath [pkgs.coreutils pkgs.util-linux pkgs.iproute2])];
    } (builtins.readFile (./. + "/${name}.nu"));
  mounts = import ./mounts.nix pkgs;
  guard = {
    triggers = [identity];
    check = [(script "drained") base "${package}/usr/bin/cilium-dbg"] ++ cfg.drainCheck;
  };
in {
  _class = "service";
  imports = [(lib.modules.importApply ./broker/service-module.nix top)];
  options.idr.cilium = {
    namespacePath = mkOption {
      type = types.nullOr types.str;
      readOnly = true;
      internal = true;
      description = "Effective systemd network namespace path, or null for root.";
    };
    package = mkOption {
      type = types.package;
      default = top.self.packages.${system}.cilium;
      defaultText = lib.literalMD "IDR's Cilium package for the host";
      description = "Agent image filesystem with the matching CNI plugin and crds attribute.";
    };
    api = mkOption {
      type = kubernetes.types.api;
      description = "Bootstrap API endpoint with its CA and either a client certificate and key or the agent ServiceAccount tokenFile in a dedicated directory.";
    };
    nodeName = mkOption {
      type = types.nullOr (types.strMatching "[a-z0-9]([a-z0-9.-]*[a-z0-9])?");
      default = null;
      description = "Static Kubernetes Node name shared with kubelet, unless identityFile supplies it.";
    };
    identityFile = mkOption {
      type = types.nullOr (types.addCheck types.externalPath (path: let
        p = toString path;
      in
        lib.all (part: !lib.elem part ["" "." ".."]) (lib.tail (lib.splitString "/" p))
        && !(lib.hasPrefix "/run/idr-cilium/" p)));
      default = null;
      description = "Dedicated absolute path to the parent's root-owned version 1 JSON file with nodeName and nodeIPs. Replaces nodeName, ipv4-node and ipv6-node.";
    };
    settings = mkOption {
      type = types.lazyAttrsOf (types.nullOr (types.oneOf [types.str types.bool types.int types.float top.idr-lib.types.settingsSecret]));
      default = {};
      description = "Native cilium-agent config directory values. A secret becomes its file name inside the agent. Defaults to Kubernetes IPAM, CRD identities and kube-system with health probes and L7 proxy disabled.";
    };
    metricsPort = mkOption {
      type = types.port;
      default = 9962;
      description = "Loopback port of the agent's Prometheus metrics, which it serves on a machine that collects telemetry. Your own settings.prometheus-serve-addr replaces it.";
    };
    extraBinDirs = mkOption {
      type = types.listOf types.str;
      default = [];
      description = "Further CNI plugin directories for the runtime, such as those of chained plugins.";
    };
    drainCheck = mkOption {
      type = types.addCheck (types.listOf (types.coercedTo types.path (path: "${path}") types.str)) (v: v != [] && lib.hasPrefix "/" (lib.head v));
      description = "Absolute command and arguments verifying on the host that admission stays closed and the runtime has completed sandbox teardown.";
    };
    chainedPlugins = mkOption {
      type = types.listOf (types.attrsOf types.raw);
      default = [];
      description = "CNI plugin configurations that the runtime runs after Cilium for every Pod. Cilium then publishes its own plugin with these in place of the generated chain. Provide their programs in the runtime's CNI bin_dirs.";
    };
    cni = mkOption {
      type = types.raw;
      readOnly = true;
      description = "Runtime handoff with binDirs, confDir, the sharedMount group to attach at /run/cilium, its lifetime service, the datapath identity and a host healthCheck command. Probe a Service separately before admitting work.";
    };
    crds = mkOption {
      type = types.package;
      readOnly = true;
      description = "Version-matched CRD directory for the cluster owner.";
    };
  };
  config = {
    assertions = [
      {
        assertion =
          (cfg.nodeName == null)
          != (cfg.identityFile == null)
          && (cfg.identityFile == null || lib.all (key: !(settings ? ${key})) addresses);
        message = "Give Cilium ${unit} either nodeName and native node addresses, or identityFile without nodeName, ipv4-node or ipv6-node.";
      }
      {
        assertion = !hostNetwork || !needsPrivate;
        message = "Cilium IPsec, IPIP termination and L7 proxying need a private namespace that can be retired with the agent. Their kernel policies, keys, tunnel devices or routing rules can survive agent removal.";
      }
      {
        assertion = affirmative (settings.restore or true);
        message = "Leave Cilium restore enabled so restarts recover live endpoints and reserve their Pod IPs.";
      }
      {
        assertion = lib.isString values.nodeport-addresses && lib.trim values.nodeport-addresses != "";
        message = "Use explicit nodeport-addresses CIDRs for Service publication. Omit the setting for loopback only.";
      }
      {
        assertion = lib.all (key: lib.isString (settings.${key} or "")) addresses;
        message = "Specify Cilium ipv4-node and ipv6-node as IP address strings or auto.";
      }
      {
        assertion = (enabled "ipv4" || enabled "ipv6") && (underlay == "auto" || (lib.elem underlay ["ipv4" "ipv6"] && enabled underlay));
        message = "Cilium ${unit} needs an enabled IP family for its tunnel underlay. Use auto, ipv4 or ipv6.";
      }
      {
        assertion = config.idr.network.join != null || config.idr.network.placement != null || config.idr.network.namespace == unit;
        message = "Select the network namespace for Cilium ${unit} explicitly.";
      }
      {
        assertion =
          lib.isBool replacement
          && lib.isBool (flag "force-device-detection")
          && (!hostNetwork
            || !replacement
            || (
              !(flag "force-device-detection")
              && lib.isString devices
              && lib.all (dev: builtins.match "[a-zA-Z0-9_.:-]{1,15}" dev != null) (lib.splitString "," devices)
            ));
        message = "Use booleans for Cilium kube-proxy-replacement and force-device-detection. On root or physical, replacement needs an explicit comma-separated list of device names without automatic detection.";
      }
      {
        assertion =
          (disabled replacement && disabled (flag "enable-bpf-masquerade"))
          || affirmative (values.install-iptables-rules or true);
        message = "Cilium ${unit} needs install-iptables-rules = true for kube-proxy replacement or BPF masquerading. Enable it explicitly on root or physical only if Cilium may manage those rules.";
      }
      {
        # installDirectRoute uses RouteReplace with RTPROT_KERNEL, which
        # neither marks ownership nor preserves the previous route.
        assertion = flag "auto-direct-node-routes" == false;
        message = "Cilium auto-direct-node-routes can replace existing kernel routes on surviving interfaces. Declare peer routes on the namespace instead.";
      }
      {
        # The loader falls back to a replacing netlink attachment on
        # EBUSY, which can evict a foreign XDP program and outlive bpffs.
        assertion =
          (settings.node-port-acceleration or "disabled")
          == "disabled"
          && (settings.bpf-lb-acceleration or "disabled") == "disabled"
          && flag "enable-xdp-prefilter" == false;
        message = "Cilium's XDP prefilter and load-balancer acceleration can replace unrelated programs and survive retirement. Keep them disabled.";
      }
      {
        assertion = (api.client == null) != (token == null);
        message = "Give Cilium ${unit} exactly one of api.client or api.tokenFile.";
      }
      {
        assertion =
          token
          == null
          || (
            (!(token ? source) || top.idr-lib.isFileSource token.source)
            && dirOf (toString token.path) != "/"
            && !(lib.hasPrefix "${builtins.storeDir}/" (toString token.path))
          );
        message = "Cilium ${unit} needs api.tokenFile from a regular runtime file in its own directory. Use a path-only source outside the Nix store. SOPS and generated secrets cannot provide the required directory bind.";
      }
      {
        assertion = config.idr.slice.enable && !(lib.elem slice ["-" "system" "user" "machine"]);
        message = "Cilium ${unit} needs a dedicated node slice.";
      }
      {
        assertion = conflicts == [] && lib.all (key: builtins.match "[a-z0-9][a-z0-9-]*" key != null) (lib.attrNames settings);
        message = "Use Cilium config keys without -- and leave agent paths to ${unit}. Conflicts: ${lib.concatStringsSep ", " conflicts}";
      }
    ];
    idr.cilium = {
      inherit cni;
      inherit (package) crds;
    };
    idr.preset.enable = false;
    idr.slice.enable = true;
    idr.network = {
      confine = false;
      units = [owner];
      onResolversChange = lib.mkDefault "restart";
    };
    # Reading the filtered settings here would need the node addresses, which
    # depend on the units.
    idr.telemetry = lib.mkIf (cfg.settings.prometheus-serve-addr or null == null) {
      metrics.agent = {
        format = "prometheus";
        tcp.port = cfg.metricsPort;
      };
      alerts.cilium-agent.rules = let
        source = ''source="${unit}"'';
      in
        lib.mapAttrsRecursive (_: lib.mkDefault) {
          CiliumControllersFailing = {
            expr = "max by (machine, source) (cilium_controllers_failing{${source}}) > 0";
            for = "15m";
            annotations.summary = "Tasks of the Cilium agent ${unit} on {{ $labels.machine }} keep failing. nsenter -t $(systemctl show -P MainPID ${unit}) -m -r /usr/bin/cilium-dbg status names them.";
          };
          CiliumEndpointRegenerationFailing = {
            expr = ''sum by (machine, source) (increase(cilium_endpoint_regenerations_total{${source},outcome="fail"}[10m])) > 0'';
            for = "15m";
            annotations.summary = "The Cilium agent ${unit} on {{ $labels.machine }} keeps failing to apply network changes to its Pods.";
          };
          CiliumEndpointRegenerationSlow = {
            expr = let
              time = part: ''sum by (machine, source) (rate(cilium_endpoint_regeneration_time_stats_seconds_${part}{${source},scope="total",status="success"}[10m]))'';
            in "${time "sum"} / ${time "count"} > 30";
            for = "10m";
            annotations.summary = "Applying a network change to a Pod takes the Cilium agent ${unit} over 30 seconds on {{ $labels.machine }}.";
          };
          CiliumMapFull = {
            expr = "max by (machine, source, map_name) (cilium_bpf_map_pressure{${source}}) > 0.9";
            for = "10m";
            annotations.summary = "The map {{ $labels.map_name }} of the Cilium agent ${unit} on {{ $labels.machine }} is over 90% full. Once it is full, Pods or Services can lose connections.";
          };
        };
    };
    idr.secrets-used = secrets;
    idr.secrets-restarts = targets;
    idr.sharedMounts.${cni.sharedMount} = {
      source = run;
      target = "${root}/run/cilium";
      requires = [lifetime];
      create = {
        enable = true;
        mode = "0750";
      };
    };
    idr.drain.units.${owner} = guard;

    systemd.services.${owner} = {
      description = "Hold the Cilium datapath of ${unit}";
      stopIfChanged = true;
      unitConfig.StartLimitIntervalSec = 0;
      # Pins in the host mount namespace outlive the agent. nsenter opens
      # PID 1's mount namespace while the network is the worker's.
      serviceConfig = hardening.hostMounts {
        Type = "oneshot";
        RemainAfterExit = true;
        Restart = "on-failure";
        RestartSec = 5;
        User = "root";
        CapabilityBoundingSet = ["CAP_NET_ADMIN" "CAP_NET_RAW" "CAP_SYS_ADMIN" "CAP_SYS_CHROOT" "CAP_SYS_PTRACE"];
        RestrictNamespaces = "mnt";
        RestrictAddressFamilies = ["AF_UNIX" "AF_INET" "AF_INET6" "AF_NETLINK" "AF_PACKET"];
        SystemCallFilter = ["@system-service" "@mount" "~@keyring" "~@memlock" "~@resources" "~pivot_root" "~userfaultfd"];
        ExecStart = "${mounts} start ${base} ${lifetime} ${cni.identity}";
      };
    };
    process.argv = [(script "start") base lifetime cni.identity "${package}" "${file}" config.idr.network.namespace];
    systemd.service = {
      description = "Cilium agent for ${
        if cfg.nodeName == null
        then unit
        else cfg.nodeName
      }";
      after = targets;
      wants = targets;
      serviceConfig = hardening.network {
        DynamicUser = false;
        User = "root";
        LimitMEMLOCK = "infinity";
        # Rebuild the image's read-only directories, enter the root and
        # attach the agent's programs to this worker's network and slice.
        CapabilityBoundingSet =
          [
            "CAP_CHOWN"
            "CAP_DAC_OVERRIDE"
            "CAP_NET_ADMIN"
            "CAP_NET_RAW"
            "CAP_SYS_ADMIN"
            "CAP_SYS_CHROOT"
          ]
          ++ lib.optional (!disabled (flag "enable-l7-proxy")) "CAP_KILL"
          ++ lib.optional (metricsPort > 0 && metricsPort < 1024) "CAP_NET_BIND_SERVICE";
        ReadWritePaths = ["/run/idr-cilium"];
        # The agent binds its slice by the full host path and configures
        # network sysctls. The binds below protect machine-wide settings.
        ProtectControlGroups = true;
        ProtectKernelTunables = false;
        RestrictNamespaces = "mnt net";
        RestrictAddressFamilies = ["AF_UNIX" "AF_INET" "AF_INET6" "AF_NETLINK" "AF_PACKET"];
        SystemCallFilter = ["@system-service" "@mount" "bpf" "perf_event_open" "~@keyring" "~pivot_root" "~userfaultfd"];
        UMask = "0022";
        Restart = "on-failure";
        PrivateMounts = true;
        ExecStartPre =
          ["${pkgs.util-linux}/bin/flock /run/idr-cilium/claim.lock ${mounts} inspect ${base} ${file}${lib.optionalString needsRetirement " ${config.idr.network.namespace}"}"]
          ++ lib.optional (cfg.identityFile != null || staticIPs != {}) "${mounts} verify ${base} ${kubernetes.kubeconfigFile pkgs api} ${pkgs.kubectl}/bin/kubectl";
        BindPaths = [
          "${base}/sys:${root}/sys"
          "/sys/fs/cgroup:${root}/sys/fs/cgroup"
          "/proc:${root}/proc"
          "/dev:${root}/dev"
          "${base}/bpf:${root}/sys/fs/bpf"
        ];
        BindReadOnlyPaths =
          [
            "${package}/usr:${root}/usr"
            "/proc/sys/kernel:${root}/proc/sys/kernel"
            "-/proc/sys/net/core/bpf_jit_enable:${root}/proc/sys/net/core/bpf_jit_enable"
            "${kubeconfig}:${root}/kubeconfig"
            "${api.caFile}:${root}/auth/ca"
          ]
          ++ lib.optional chains "${chain}:${root}/chain.conflist"
          ++ lib.optional ipip "-/proc/sys/net/core/fb_tunnels_only_for_init_net:${root}/proc/sys/net/core/fb_tunnels_only_for_init_net"
          ++ lib.optionals hostNetwork [
            "/proc/sys/net/ipv4/ip_forward:${root}/proc/sys/net/ipv4/ip_forward"
            "/proc/sys/net/ipv4/conf/all/forwarding:${root}/proc/sys/net/ipv4/conf/all/forwarding"
            "/proc/sys/net/ipv6/conf/all/forwarding:${root}/proc/sys/net/ipv6/conf/all/forwarding"
            "/proc/sys/net/ipv4/conf/all/rp_filter:${root}/proc/sys/net/ipv4/conf/all/rp_filter"
            "-/proc/sys/net/ipv4/fib_multipath_use_neigh:${root}/proc/sys/net/ipv4/fib_multipath_use_neigh"
          ]
          ++ lib.optionals (api.client != null) [
            "${api.client.cert.path}:${root}/auth/cert"
            "${api.client.certKey.path}:${root}/auth/key"
          ]
          ++ lib.mapAttrsToList (key: value: "${value.path}:${root}/auth/setting-${key}") secretSettings;
      };
    };
  };
}
