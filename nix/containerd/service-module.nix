top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkOption mkDefault types;
  inherit (top.idr-lib) isSecret mapSettingsSecrets;
  pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
  unit = config.systemd.unitName;
  workerDaemon = import ../lib/worker-daemon.nix;
  cfg = config.idr.containerd;
  s = cfg.settings;
  p = s.plugins;
  cri = cfg.cri.enable;
  # The shim adds a slash and a SHA-256 hex digest to socket_dir. Linux
  # allows 107 bytes in all, leaving 35 for the name in /run/<name>/s.
  runName =
    if builtins.stringLength unit <= 35
    then unit
    else "idr-ctd-${builtins.substring 0 24 (builtins.hashString "sha256" unit)}";
  base = "/run/${runName}";
  grpc = "io.containerd.server.v1.grpc";
  tcp = "io.containerd.server.v1.grpc-tcp";
  criServer = "io.containerd.grpc.v1.cri";
  server = p.${criServer} or {};
  streaming = server.x509_key_pair_streaming or {};
  streamCert = (streaming.tls_cert_file or "") != "";
  streamKey = (streaming.tls_key_file or "") != "";
  listener = p.${tcp} or {};
  listening =
    cri
    && !(server.disable_tcp_service or true)
    && (listener.address or "") != ""
    && !lib.elem tcp disabled;
  supplied = key: (listener.${key} or "") != "";
  ttrpc = "io.containerd.server.v1.ttrpc";
  shim = "io.containerd.shim.v1.manager";
  nri = "io.containerd.nri.v1.nri";
  metrics = "io.containerd.server.v1.metrics";
  runtime = "io.containerd.cri.v1.runtime";
  images = "io.containerd.cri.v1.images";
  transfer = "io.containerd.transfer.v1.local";
  debug = "io.containerd.server.v1.debug";
  debugAddress = p.${debug}.address or "";
  level = s.debug.level or "info";
  handlers = p.${runtime}.containerd.runtimes or {};
  defaultHandler = p.${runtime}.containerd.default_runtime_name or "runc";
  imageConfig = p.${images} or {};
  registry = imageConfig.registry or {};
  snapshotter = imageConfig.snapshotter or "overlayfs";
  platforms = imageConfig.runtime_platforms or {};
  # Image pulls honor runtime_platforms first. Container creation uses
  # the handler's snapshotter independently, even for the same handler.
  snapshottersOf = entries: lib.filter (v: v != "") (lib.mapAttrsToList (_: r: r.snapshotter or "") entries);
  selected = lib.unique ([snapshotter] ++ snapshottersOf (handlers // platforms));
  requiredSnapshotters = lib.unique (lib.optionals cri (selected ++ snapshottersOf handlers) ++ cfg.transferSnapshotters);
  # Native clients supply their own unpack_config. Without one, the
  # Linux transfer plugin defaults to overlayfs and optional EROFS.
  defaults =
    if cri
    then lib.unique (selected ++ cfg.transferSnapshotters)
    else ["overlayfs"];
  # Even local pulls require the transfer plugin to initialize. Its Linux
  # defaults require overlayfs and provide no unpacker for e.g. native.
  unpack = map (name: {
    snapshotter = name;
    platform =
      if name == "erofs"
      then "linux(+erofs)"
      else "linux";
    differ =
      if name == "erofs"
      then "erofs"
      else "walking";
    optional = !(lib.elem name defaults);
  }) (lib.unique (["overlayfs" "erofs"] ++ defaults));
  # CheckLocalImagePullConfigs also switches to local mode implicitly.
  localPull =
    imageConfig.use_local_image_pull or false
    || !(imageConfig.disable_snapshot_annotations or true)
    || imageConfig.discard_unpacked_layers or false
    || imageConfig.image_pull_with_sync_fs or false
    || imageConfig.max_concurrent_downloads or 3 != 3
    || lib.any (field: registry.${field} or {} != {}) ["mirrors" "configs" "auths"];
  unpackConfig = p.${transfer}.unpack_config or unpack;
  needed = lib.unique (lib.optionals (cri && !localPull) selected ++ cfg.transferSnapshotters);
  # getApplier selects a matching differ when none is named. Failed
  # optional entries are skipped and cannot cover a requested platform.
  available = entry:
    (entry.snapshotter or "")
    != ""
    && !lib.elem "io.containerd.snapshotter.v1.${entry.snapshotter}" disabled
    && ((entry.differ or "") == "" || !lib.elem "io.containerd.differ.v1.${entry.differ}" disabled);
  usable = lib.filter available unpackConfig;
  # An OS by itself implies the host architecture. With the default
  # check_platform_supported=false, transfer matches the OS alone.
  covers = name: entry: let
    parts = lib.splitString "/" (lib.toLower (entry.platform or ""));
    os = lib.head parts;
    linux = os == "linux" || lib.hasPrefix "linux(" os;
    strict = p.${transfer}.check_platform_supported or false;
    arch = systemdPackage.stdenv.hostPlatform.go.GOARCH;
    compatible = value:
      value
      == arch
      || (arch == "amd64" && lib.elem value ["x86_64" "x86-64"])
      || (arch == "arm64" && value == "aarch64");
  in
    (entry.snapshotter or "")
    == name
    && (
      if lib.length parts == 1
      then linux || compatible os || (!strict && os != "" && !(lib.systems.parse.kernels ? ${os}))
      else linux && (!strict || compatible (lib.elemAt parts 1))
    );
  # The podsandbox controller loads both CRI services independently of
  # the gRPC frontend. Native sandbox controllers still work without it.
  criPlugins = [criServer runtime images "io.containerd.podsandbox.controller.v1.podsandbox"];
  required = lib.unique ([
      grpc
      ttrpc
      shim
      "io.containerd.runtime.v2.task"
      "io.containerd.grpc.v1.namespaces"
      "io.containerd.grpc.v1.tasks"
      "io.containerd.grpc.v1.containers"
      "io.containerd.grpc.v1.sandboxes"
    ]
    ++ lib.optionals cri (criPlugins ++ ["io.containerd.sandbox.controller.v1.shim"])
    ++ lib.optional (cri || cfg.transferSnapshotters != []) transfer
    ++ map (name: "io.containerd.snapshotter.v1.${name}") requiredSnapshotters
    ++ lib.optional listening tcp
    ++ lib.optional (cfg.metricsPort != null) metrics ++ (s.required_plugins or []));
  disabled = lib.unique (lib.optionals (!cri) criPlugins ++ (s.disabled_plugins or []));
  paths = {
    root = "/var/lib/${unit}";
    state = "${base}/state";
    socket = p.${grpc}.address;
    ttrpcSocket = p.${ttrpc}.address;
    nriSocket = p.${nri}.socket_path;
  };
  pathOption = key: description:
    mkOption {
      inherit description;
      type = types.externalPath;
      readOnly = true;
      default = paths.${key};
      defaultText = lib.literalMD "Derived from the unit name and the effective containerd settings.";
    };
  socketPath = limit: path:
    lib.isString path
    && lib.hasPrefix "/" path
    && builtins.stringLength path <= limit
    && lib.all (component: !(lib.elem component ["" "." ".."])) (lib.tail (lib.splitString "/" path));
  managed = ["version" "root" "state" "grpc" "ttrpc" "metrics" "imports"];
  # The TOML decoder also matches struct fields case-insensitively. A
  # second spelling can otherwise bypass the checked value.
  canonical = fields: settings:
    lib.all (key: key == lib.toLower key || !(lib.elem (lib.toLower key) fields)) (lib.attrNames settings);
  snapshotPlugins = lib.filterAttrs (name: _: lib.hasPrefix "io.containerd.snapshotter." name && !lib.elem name disabled) p;
  proxyAddresses = short: plugin:
    lib.mapAttrs (_: proxy: proxy.address)
    (lib.filterAttrs (name: proxy: lib.elem proxy.type [short plugin] && !lib.elem "${plugin}.${name}" disabled)
      (s.proxy_plugins or {}));
  mirrors = (registry.mirrors or {}) != {};
  # Both digest and tag resolution require the pull capability. An empty
  # capabilities list would instead enable all default capabilities.
  refusal = {
    server = "https://unused.invalid";
    capabilities = ["resolve"];
  };
  hosts = cfg.registries // lib.optionalAttrs (!cfg.allowUndeclaredRegistries && !(cfg.registries ? _default)) {_default = refusal;};
  hostsDirectory = pkgs.linkFarm "containerd-${unit}-registries" (lib.mapAttrsToList (host: entry: {
      name = "${host}/hosts.toml";
      path = (pkgs.formats.toml {}).generate "hosts.toml" (mapSettingsSecrets (secret: toString secret.path) entry);
    })
    hosts);
  # Containerd reads these files, and the files they name, at every pull:
  # a changed secret needs no restart.
  registrySecrets = (template cfg.registries).secrets;
  # The files are in the store, where a header would carry its value.
  headers = value:
    if lib.isAttrs value && !isSecret value && !(value ? outPath)
    then
      lib.concatLists (lib.mapAttrsToList (key: inner:
        if lib.toLower key == "header"
        then [inner]
        else headers inner)
      value)
    else [];
  credential = header: (template header).secrets != [] || (lib.isAttrs header && lib.any (key: lib.toLower key == "authorization") (lib.attrNames header));
  # Without a path the CRI image service inherits both containerd and
  # Docker's machine-wide trust and credentials. Legacy mirrors and
  # config_path are mutually exclusive.
  settings =
    lib.recursiveUpdate (lib.optionalAttrs cri {
      plugins =
        lib.optionalAttrs (!mirrors) {
          ${images}.registry.config_path =
            if hosts == {}
            then "/etc/containerd/${unit}/certs.d"
            else "${hostsDirectory}";
        }
        // lib.optionalAttrs (defaults != ["overlayfs"]) {
          ${transfer}.unpack_config = unpack;
        };
    })
    s
    // {
      version = 4;
      inherit (paths) root state;
      required_plugins = required;
      disabled_plugins = disabled;
    };
  value = types.oneOf [types.bool types.int types.float types.str types.path top.idr-lib.types.settingsSecret (types.listOf value) (types.attrsOf value)] // {description = "TOML value or runtime secret";};
  # The CRI runtime logs its complete configuration, including custom
  # handler options. Keep file references as paths and reject any remaining
  # literal secrets in that plugin before rendering.
  runtimePath = ["plugins" runtime];
  fileFields =
    map (key: ["plugins" tcp key]) ["tls_key" "tls_ca" "tls_cert"]
    ++ map (key: ["plugins" criServer "x509_key_pair_streaming" key]) ["tls_key_file" "tls_cert_file"]
    ++ lib.concatMap (name: let
      handler = runtimePath ++ ["containerd" "runtimes" name];
    in [(handler ++ ["base_runtime_spec"]) (handler ++ ["options" "ConfigPath"])]) (lib.attrNames handlers);
  files = lib.filter (path: isSecret (lib.attrByPath path null settings)) fileFields;
  fileSecrets = map (path: lib.getAttrFromPath path settings) files;
  resolved = lib.updateManyAttrsByPath (map (path: {
      inherit path;
      update = secret: toString secret.path;
    })
    files)
  settings;
  template = settings:
    top.idr-lib.secretSettings {
      inherit pkgs;
      name = "containerd-${unit}";
      inherit settings;
    };
  # All handlers in a user namespace, only Nix handlers on the host.
  hostHandlers = cfg.nixSnapshotter.hostHandlers or [];
  adaptedHandlers =
    if isolated
    then lib.attrNames handlers
    else hostHandlers;
  adapted =
    if cri && adaptedHandlers != []
    then lib.recursiveUpdate resolved {plugins.${runtime}.containerd.runtimes = lib.genAttrs adaptedHandlers (_: {runtime_path = shimPath;});}
    else resolved;
  rendered = template adapted;
  # The resolver logs custom headers at debug level. Go also forwards
  # custom headers across registry redirects, independent of log level.
  unredacted = lib.filterAttrs (name: _: lib.toLower name != "authorization") (registry.headers or {});
  secret = rendered.secrets != [];
  # The worker owns base. Keep its writable settings directory under a
  # host-owned parent so it cannot redirect the host's next render or cleanup.
  private =
    if isolated
    then "/run/idr-containerd-settings/${runName}"
    else "${base}/settings";
  cleanSettings =
    if isolated
    then "${pkgs.coreutils}/bin/rm -rf -- ${private}"
    else "${pkgs.coreutils}/bin/rm -f ${private}/config.json ${private}/config.toml";
  convert = pkgs.writers.writeNu "containerd-toml" ''
    def main [input: path, output: path] {
      open --raw $input | from json | to toml | save --force $output
    }
  '';
  file =
    if secret
    then
      pkgs.runCommand "containerd-placeholder.toml" {} ''
        ${convert} ${rendered.placeholders} "$out"
      ''
    else (pkgs.formats.toml {}).generate "containerd.toml" adapted;
  daemon = "${cfg.package}/bin/containerd";
  # Containerd records the absolute result of looking up the shim in
  # PATH. Give each daemon and shim pair a distinct lookup path without
  # wrapping or changing the packaged executables.
  isolated = cfg.isolation != null;
  adapter = pkgs.callPackage ./shim {containerd = cfg.package;};
  generation =
    pkgs.linkFarm "idr-containerd-runtime" ({bin = "${cfg.package}/bin";}
      // lib.optionalAttrs (isolated || hostHandlers != []) {shim = "${adapter}/bin";});
  shimPath = "${generation}/shim/containerd-shim-idr-v2";
  # Shims of every generation look up runc through this link, so that exec
  # and new containers in existing Pods use the deployed runc, as on a
  # distribution. The worker's root in a user namespace cannot replace it.
  runcHome = "/run/idr-containerd-runc/${runName}";
  sharedStore = cfg.nixSnapshotter.enable or false;
  # Outside the runtime directory, which the worker's root owns in a user namespace.
  gcroots =
    if isolated
    then "/run/idr-containerd-roots/${runName}"
    else "${base}/gcroots";
  roots = "${lib.getExe (pkgs.callPackage ./roots {})} ${base} ${gcroots}";
  collect = action: "${roots} ${action} ${unit}.service ${systemdPackage}/bin/systemctl" + lib.optionalString isolated " ${cfg.isolation.cgroup}";
  checked = pkgs.runCommand "containerd-checked" {} ''
    ${daemon} --config ${file} config dump > /dev/null
    touch "$out"
  '';
  # unshare execs this in the new UTS namespace, which then execs the daemon.
  nodeName = pkgs.writers.writeNu "containerd-node-name" ''
    def --wrapped main [identity: path, program: path, ...args: string] {
      open $identity | get nodeName | save --raw --force /proc/sys/kernel/hostname
      exec $program ...$args
    }
  '';
  drain = pkgs.writers.writeNu "containerd-drain" (builtins.readFile ./drain.nu);
  # A new build or version of the same plugin package replaces the binaries
  # under running sandboxes, as distributions do. Another package or
  # directory still drains.
  pluginDirectory = path: let
    parts = builtins.match "${builtins.storeDir}/[0-9a-z]{32}-([^/]+)(.*)" (builtins.unsafeDiscardStringContext "${path}");
  in
    if parts == null
    then path
    else (builtins.parseDrvName (lib.head parts)).name + lib.last parts;
  cni = p.${runtime}.cni;
  # Old binaries survive, but their endpoints, mounts and the runtime
  # and networking needed to remove a sandbox must remain compatible.
  identity = {
    inherit cri;
    inherit (paths) root state socket ttrpcSocket;
    shim = p.${shim};
    disabledSnapshotters = lib.sort builtins.lessThan (lib.filter (lib.hasPrefix "io.containerd.snapshotter.") disabled);
    snapshotters =
      lib.filterAttrs (_: fields: fields != {})
      (lib.mapAttrs (_: lib.filterAttrs (key: _: lib.elem key ["root_path" "pool_name"])) snapshotPlugins);
    snapshotProxies = proxyAddresses "snapshot" "io.containerd.snapshotter.v1";
    sandboxProxies = proxyAddresses "sandbox" "io.containerd.sandbox.controller.v1";
    runtime =
      lib.optionalAttrs cri {
        inherit snapshotter defaultHandler platforms;
        inherit (p.${runtime}) netns_mounts_under_state_dir;
        cni = cni // lib.optionalAttrs (cni ? bin_dirs) {bin_dirs = map pluginDirectory (lib.toList cni.bin_dirs);};
        inherit (paths) nriSocket;
        inherit handlers;
      }
      // lib.optionalAttrs (hostHandlers != []) {inherit hostHandlers;};
  };
in {
  _class = "service";
  imports = [
    top.self.modules.service.telemetry
    (lib.modules.importApply ./alerts.nix {inherit unit;})
  ];
  options.idr.containerd = {
    package = lib.mkPackageOption pkgs "containerd" {};
    runc = lib.mkPackageOption pkgs "runc" {};
    cri.enable = lib.mkEnableOption "the CRI runtime and image APIs on the local containerd socket";
    transferSnapshotters = mkOption {
      type = types.listOf types.nonEmptyStr;
      default = [];
      internal = true;
      description = ''
        Snapshotters for which client modules require a transfer unpacker
        on the host platform, independently of CRI and its pull mode.
        Included in generated CRI defaults and checked against native settings.
      '';
    };
    settings = mkOption {
      type = types.attrsOf value;
      default = {};
      description = ''
        Native containerd v4 TOML. The module supplies version, root, state
        and the plugin requirements of the local runtime. A secret supplies
        a path for server TLS keys and certificates, CRI base specs and
        runtime ConfigPath. Other fields take its text where safe.
      '';
    };
    registries = mkOption {
      type = types.attrsOf (types.attrsOf value);
      default = {};
      example = lib.literalExpression ''
        {
          "images.example.com" = {
            server = "https://images.example.com";
            capabilities = ["pull" "resolve"];
          };
        }
      '';
      description = ''
        containerd's `hosts.toml` for CRI image pulls by registry host, as
        Nix attributes. `_default` applies to every other host. A secret
        stands for the path of its file, as `ca` and `client` take it.
        With entries here, or with undeclared registries refused, CRI reads
        no files in `/etc/containerd/<service>/certs.d`.
      '';
    };
    allowUndeclaredRegistries = mkOption {
      type = types.bool;
      default = true;
      description = ''
        Whether CRI image pulls reach a registry that has no entry in
        `registries` when `_default` is absent. Otherwise they are refused.
      '';
    };
    metricsPort = mkOption {
      type = types.nullOr types.port;
      default = null;
      description = "Loopback port for the Prometheus endpoint declared to IDR telemetry.";
    };
    workerLayout = mkOption {
      type = types.raw;
      readOnly = true;
      internal = true;
      description = "Directories, binds, ID-mapped views and launcher roles of this runtime inside a worker with a user namespace.";
    };
    isolation = mkOption {
      type = types.nullOr (types.submodule {
        options = {
          launcher = mkOption {
            type = types.functionTo (types.listOf types.str);
            description = "Command prefix by role that starts a program as root of the worker's user namespace and joins its namespaces.";
          };
          cgroup = mkOption {
            type = types.strMatching "/sys/fs/cgroup/.*[.]service";
            description = "Delegated cgroup that holds the daemon, its shims and its Pods across daemon restarts.";
          };
        };
      });
      default = null;
      internal = true;
      description = "Run the daemon inside the namespaces of a Kubernetes worker with a user namespace of its own. Set by kubernetes-node.";
    };
    nodeNameFile = mkOption {
      type = types.nullOr types.externalPath;
      default = null;
      internal = true;
      description = "Version 1 JSON file whose nodeName the daemon gets as hostname in a UTS namespace of its own, so that host network Pods see their Node's name. A worker with a user namespace has it already.";
    };
    admissionCheck = mkOption {
      type = types.listOf (types.coercedTo types.path (path: "${path}") types.str);
      default = [];
      description = "Read-only host command and arguments that verify admission is closed before checking the outgoing runtime for work.";
    };
    paths = {
      root = pathOption "root" "Persistent root as seen by containerd.";
      state = pathOption "state" "Transient state retained across daemon restarts.";
      socket = pathOption "socket" "Unix socket for native clients and, when enabled, CRI.";
      ttrpcSocket = pathOption "ttrpcSocket" "Unix socket for shim events.";
      nriSocket = pathOption "nriSocket" "Configured socket path for external NRI plugins.";
    };
  };

  config = {
    assertions = [
      {
        assertion =
          canonical (managed ++ ["plugins" "disabled_plugins" "required_plugins" "proxy_plugins" "cgroup" "debug"]) s
          && canonical ["path"] (s.cgroup or {})
          && canonical ["level"] (s.debug or {})
          && canonical ["address" "tls_ca" "tls_key" "tls_cert" "tls_common_name"] listener
          && canonical ["disable_tcp_service" "enable_tls_streaming" "x509_key_pair_streaming"] server
          && canonical ["tls_cert_file" "tls_key_file"] streaming
          && canonical ["unpack_config" "check_platform_supported"] (p.${transfer} or {})
          && lib.all (id: canonical ["address"] (p.${id} or {})) [grpc ttrpc debug]
          && canonical ["socket_dir"] p.${shim}
          && canonical ["socket_path"] p.${nri}
          && lib.all (canonical ["root_path" "pool_name"]) (lib.attrValues snapshotPlugins)
          && canonical ["registry" "snapshotter" "runtime_platforms"] imageConfig
          && canonical ["headers" "mirrors" "config_path"] registry
          && canonical ["containerd" "netns_mounts_under_state_dir"] (p.${runtime} or {})
          && canonical ["default_runtime_name" "runtimes"] (p.${runtime}.containerd or {})
          && lib.all (canonical ["options" "base_runtime_spec" "snapshotter"]) (lib.attrValues handlers)
          && lib.all (name: canonical ["runtime_type" "runtime_path"] handlers.${name}) hostHandlers;
        message = "containerd ${unit}: use the native lowercase spelling for fields managed or checked by the module.";
      }
      {
        assertion = lib.intersectLists managed (lib.attrNames s) == [];
        message = "containerd ${unit}: omit version, root, state and imports, and put server settings under the v4 plugins.";
      }
      {
        assertion =
          lib.all (id: lib.isString id && lib.hasInfix "." id) (disabled ++ required)
          && lib.intersectLists disabled required == [];
        message = "containerd ${unit}: use fully qualified plugin IDs and do not disable required plugins or contradict cri.enable.";
      }
      {
        # Without a certificate the Linux TCP server silently ignores
        # tls_ca and tls_key and starts in plaintext.
        assertion =
          !listening
          || !(lib.any supplied ["tls_ca" "tls_key" "tls_cert" "tls_common_name"])
          || (supplied "tls_cert" && supplied "tls_key");
        message = "containerd ${unit}: supply both tls_cert and tls_key to use TLS on the CRI TCP listener.";
      }
      {
        assertion = !cri || !mirrors || (registry.config_path or "") == "";
        message = "containerd ${unit}: choose either registry.mirrors or registry.config_path for CRI image pulls.";
      }
      {
        assertion =
          if cri
          then hosts == {} || lib.attrByPath ["plugins" images "registry" "config_path"] null settings == "${hostsDirectory}"
          else cfg.registries == {};
        message = "containerd ${unit}: registries and allowUndeclaredRegistries = false apply to CRI image pulls, through registry.config_path. Declare each registry host in registries and leave registry.config_path and registry.mirrors unset.";
      }
      {
        assertion = lib.all (host: builtins.match "[^/]+" host != null && !lib.elem host ["." ".."]) (lib.attrNames cfg.registries);
        message = "containerd ${unit}: name each entry of registries after a registry host, such as images.example.com:5000, or _default.";
      }
      {
        assertion = !lib.any credential (headers cfg.registries);
        message = "containerd ${unit}: a header in registries would put its value in the Nix store. Give credentials as a client key file, imagePullSecrets or a kubelet credential provider.";
      }
      {
        assertion = !cri || (!streamCert && !streamKey) || ((server.enable_tls_streaming or false) && streamCert && streamKey);
        message = "containerd ${unit}: CRI streaming certificates need enable_tls_streaming and both tls_cert_file and tls_key_file. Omit both files for self-signed TLS.";
      }
      {
        # The complete OCI spec is logged at debug level on every create.
        assertion =
          !cri
          || !(lib.any (r: isSecret (r.base_runtime_spec or null)) (lib.attrValues handlers))
          || (lib.isString level && !lib.elem (lib.toLower level) ["debug" "trace"]);
        message = "containerd ${unit}: debug and trace logging can disclose a secret base_runtime_spec.";
      }
      {
        # UpdateRuntimeConfig keeps an existing valid conflist indefinitely.
        assertion = !cri || !isSecret (p.${runtime}.cni.conf_template or null);
        message = "containerd ${unit}: a secret cni.conf_template cannot rotate the generated conflist. Have the CNI provider manage its credentials.";
      }
      {
        assertion = !cri || (template resolved.plugins.${runtime}).secrets == [];
        message = "containerd ${unit} logs the CRI runtime settings. Use a file-valued field such as options.ConfigPath for runtime secrets.";
      }
      {
        assertion = !cri || (template unredacted).secrets == [];
        message = "containerd ${unit} can disclose custom registry headers in debug logs or redirects. Supply credentials per registry or per CRI request.";
      }
      {
        assertion = !cri || handlers ? ${defaultHandler};
        message = "containerd ${unit}: default_runtime_name must select a configured runtime.";
      }
      {
        # CRI calls the local implementation directly. External clients
        # need the RPC service, which looks up the stream manager at init.
        assertion =
          cfg.transferSnapshotters
          == []
          || lib.intersectLists ["io.containerd.grpc.v1.transfer" "io.containerd.streaming.v1.manager"] disabled == [];
        message = "containerd ${unit}: transfer clients require the transfer gRPC service and streaming manager.";
      }
      {
        assertion = lib.all (name: lib.any (covers name) usable) needed;
        message = "containerd ${unit}: enabled transfer unpack_config entries must cover the host platform for ${lib.concatStringsSep ", " needed}.";
      }
      {
        assertion =
          !lib.elem transfer required
          || lib.all (entry:
            canonical ["platform" "snapshotter" "optional" "differ"] entry
            && (entry.platform or "") != ""
            && ((entry.optional or false) || available entry))
          unpackConfig;
        message = "containerd ${unit}: use lowercase unpack_config fields, specify a platform and keep the snapshotter and named differ enabled for each mandatory entry.";
      }
      {
        assertion =
          lib.all (socketPath 104) [paths.socket paths.ttrpcSocket]
          && (lib.elem debug disabled || !lib.hasPrefix "/" debugAddress || socketPath 104 debugAddress)
          && socketPath 107 paths.nriSocket
          && socketPath 42 p.${shim}.socket_dir;
        message = "containerd ${unit}: use normalized absolute Unix paths up to 104 bytes for gRPC, ttrpc and local debug, 107 for NRI and 42 for the shim socket directory.";
      }
      {
        assertion =
          (s.cgroup.path or "")
          == ""
          && (!cri
            || lib.all (r:
              lib.all (key: lib.toLower key != "shimcgroup" || r.options.${key} == "") (lib.attrNames (r.options or {})))
            (lib.attrValues handlers));
        message = "containerd ${unit}: cgroup.path and ShimCgroup would move processes out of the delegated cgroup checked at drain.";
      }
      {
        assertion = !isolated || !cri || lib.all (r: (r.runtime_type or "io.containerd.runc.v2") == "io.containerd.runc.v2" && !(r ? runtime_path) && !(r.options.SystemdCgroup or false)) (lib.attrValues handlers);
        message = "containerd ${unit}: a worker with a user namespace runs every CRI handler through its runc adapter with cgroupfs. Use runtime_type io.containerd.runc.v2 without runtime_path or SystemdCgroup.";
      }
      {
        assertion = !cri || unit != "cni";
        message = "containerd: a CRI service named cni would hide its root behind the private /var/lib/cni mount.";
      }
      {
        assertion = cfg.admissionCheck == [] || lib.hasPrefix "/" (lib.head cfg.admissionCheck);
        message = "containerd ${unit}: admissionCheck needs an absolute executable.";
      }
    ];
    idr.containerd.workerLayout = {
      owned =
        [
          # Snapshots keep file capabilities that a change of owner would
          # lose. After an isolation switch, which drains, start empty.
          {
            path = paths.root;
            mode = 448;
            reset = true;
          }
          {
            path = "${paths.root}/io.containerd.grpc.v1.cri/sandboxes";
            mode = 448;
          }
          {
            path = base;
            mode = 457;
          }
          {
            path = "${base}/runc";
            mode = 457;
          }
          {
            path = gcroots;
            mode = 448;
            hostRoot = true;
          }
        ]
        ++ lib.optional cri {
          path = "${paths.root}/cni";
          mode = 448;
        }
        ++ lib.optional sharedStore {
          path = dirOf cfg.nixSnapshotter.socket;
          mode = 448;
        };
      binds =
        lib.optional cri {
          source = "${paths.root}/cni";
          target = "/var/lib/cni";
        }
        ++ lib.optional (base != "/run/containerd") {
          source = "${base}/runc";
          target = "/run/containerd/runc";
        };
      # Image layers, and generated sandbox files that runc binds writable.
      views =
        [
          {
            name = "containerd";
            source = paths.root;
            path = paths.root;
            mapping = "worker";
            writable = false;
          }
          {
            name = "sandboxes";
            source = "${paths.root}/io.containerd.grpc.v1.cri/sandboxes";
            path = "${paths.root}/io.containerd.grpc.v1.cri/sandboxes";
            mapping = "worker";
            writable = true;
          }
        ]
        # Store paths that shared-store images bind into containers.
        ++ lib.optional sharedStore {
          name = "store";
          source = builtins.storeDir;
          path = builtins.storeDir;
          mapping = "host";
          writable = false;
        };
      roles.containerd =
        {
          owned = lib.optional secret {
            path = private;
            mode = 448;
            recursive = true;
          };
        }
        // lib.optionalAttrs isolated {inherit (cfg.isolation) cgroup;};
      roles.snapshotter = {};
    };
    idr.containerd.settings.plugins = {
      ${grpc}.address = mkDefault "${base}/containerd.sock";
      ${ttrpc}.address = mkDefault "${base}/containerd.sock.ttrpc";
      ${shim}.socket_dir = mkDefault "${base}/s";
      ${nri} = {
        socket_path = mkDefault "${base}/nri.sock";
        plugin_path = mkDefault "${paths.root}/nri/plugins";
        plugin_config_path = mkDefault "${paths.root}/nri/conf.d";
      };
      "io.containerd.internal.v1.opt".path = mkDefault "${paths.root}/opt";
      ${runtime} = lib.mkIf cri {
        netns_mounts_under_state_dir = mkDefault true;
        cdi_spec_dirs = mkDefault ["/etc/containerd/${unit}/cdi" "${base}/cdi"];
        containerd.runtimes.runc.options.SystemdCgroup = mkDefault (!isolated);
        # In a user namespace the daemon cannot set a score below its unit's
        # OOMScoreAdjust or load AppArmor profiles.
        restrict_oom_score_adj = lib.mkIf isolated (mkDefault true);
        disable_apparmor = lib.mkIf isolated (mkDefault true);
        cni = {
          bin_dirs = mkDefault ["${pkgs.cni-plugins}/bin"];
          conf_dir = mkDefault "/etc/cni/${unit}";
        };
      };
      ${metrics}.address = lib.mkIf (cfg.metricsPort != null) "127.0.0.1:${toString cfg.metricsPort}";
    };
    idr.telemetry.metrics.containerd = lib.mkIf (cfg.metricsPort != null) {
      format = "prometheus";
      tcp = {
        port = cfg.metricsPort;
        path = "/v1/metrics";
      };
    };
    idr.secrets-used = rendered.secrets ++ fileSecrets ++ registrySecrets;
    idr.secrets-restarts = rendered.restartTargets ++ map (secret: secret.restartTarget) fileSecrets;
    # runc and CNI need mounts, devices, namespace creation and cgroup
    # access. The service's restrictions would also apply to every payload.
    idr.preset.enable = false;
    idr.network.confine = false;
    idr.stateDirectories.default = paths.root;
    # A fresh mount namespace needs the previous daemon's mounted netns
    # handles, sandbox shm and task mounts, not only their directories.
    idr.sharedMounts."containerd-state-${unit}" = lib.mkIf (!isolated) {
      source = paths.state;
      propagation = "bidirectional";
      create = {
        enable = true;
        group = "root";
        mode = "0711";
        defaultAcl = false;
      };
    };
    # The alternative netns location is fixed at /var/run/netns. Give the
    # service its own persistent mount view there, separate from host netns.
    idr.sharedMounts."containerd-netns-${unit}" = lib.mkIf (!isolated && cri && !p.${runtime}.netns_mounts_under_state_dir) {
      source = "${base}/netns";
      target = "/run/netns";
      propagation = "bidirectional";
      create = {
        enable = true;
        group = "root";
        mode = "0700";
        defaultAcl = false;
      };
    };
    idr.drain = {
      triggers = [(builtins.toJSON (mapSettingsSecrets (secret: toString secret.path) identity))];
      check =
        [
          drain
          "${cfg.package}/bin/ctr"
          paths.socket
          (
            if cri
            then "${pkgs.cri-tools}/bin/crictl"
            else "-"
          )
        ]
        ++ cfg.admissionCheck;
    };
    process.argv =
      lib.optionals isolated (cfg.isolation.launcher "containerd")
      ++ lib.optionals (!isolated && cfg.nodeNameFile != null) ["${pkgs.util-linux}/bin/unshare" "--uts" nodeName cfg.nodeNameFile]
      ++ [
        daemon
        "--config"
        (
          if secret
          then "${private}/config.toml"
          else (toString file)
        )
      ];
    systemd.service = {
      description = "containerd runtime ${unit}";
      after = ["network.target" "dbus.service"];
      path = [runcHome generation] ++ lib.optional cri pkgs.iptables;
      environment.IDR_CONTAINERD_RUNTIME = toString generation;
      restartTriggers = lib.optional (pkgs.stdenv.buildPlatform.canExecute pkgs.stdenv.hostPlatform) checked;
      serviceConfig = workerDaemon isolated {
        User = "root";
        # In an isolated worker the daemon and shims live in the Pods'
        # delegated cgroup. systemd signals the tracked daemon directly.
        Delegate = !isolated;
        # Only the launcher sees these mounts. A syscall filter or a
        # privilege lock here would be inherited by every Pod through runc.
        ProtectHome = lib.mkIf isolated "read-only";
        PrivateTmp = lib.mkIf isolated "disconnected";
        PrivateIPC = lib.mkIf isolated true;
        ProtectControlGroups = lib.mkIf isolated true;
        ReadWritePaths = lib.mkIf isolated ["-${lib.escape ["\\"] cfg.isolation.cgroup}"];
        KillMode = lib.mkIf (!isolated) "process";
        TasksMax = "infinity";
        # As upstream. In a user namespace this is also the lowest score that
        # containers get, so kubelet's scores for Guaranteed Pods need it. A
        # Pod there can lower its own score as far.
        OOMScoreAdjust = lib.mkDefault (-999);
        # systemd would hand these back to host root recursively. The worker
        # prepares them for its own root and binds them in its mount view.
        StateDirectory = lib.mkIf (!isolated) ([unit] ++ lib.optional cri "${unit}/cni");
        StateDirectoryMode = "0700";
        RuntimeDirectory = lib.mkIf (!isolated) [runName "${runName}/runc" "${runName}/gcroots"];
        RuntimeDirectoryMode = "0711";
        RuntimeDirectoryPreserve = "yes";
        # Neither runc's default root for native clients nor libcni's
        # results cache follows the daemon's configured root and state.
        BindPaths = lib.mkIf (!isolated) (
          lib.optional (base != "/run/containerd") "${base}/runc:/run/containerd/runc"
          ++ lib.optional cri "${paths.root}/cni:/var/lib/cni"
        );
        # An interrupted start may have left a daemon to stop first.
        TimeoutStartSec = lib.mkIf isolated (lib.mkDefault 300);
        LoadCredential = rendered.credentials;
        # The root of a worker's user namespace is not the host's. It reads
        # secret files only through their groups, which the launcher keeps.
        SupplementaryGroups = lib.unique (map (secret: secret.group) (fileSecrets ++ registrySecrets));
        ExecStartPre =
          [
            "${roots} prepare ${pkgs.nix}/bin/nix-store ${generation}"
            "${pkgs.coreutils}/bin/install -d -m 0755 ${dirOf runcHome} ${runcHome} ${runcHome}/bin"
            "${pkgs.coreutils}/bin/ln -sfnT ${lib.getExe' cfg.runc "runc"} ${runcHome}/bin/runc"
          ]
          ++ lib.optional (isolated && secret) cleanSettings
          ++ lib.optionals secret [
            "${pkgs.coreutils}/bin/install -d -m 0700 ${private}"
            (rendered.render "${private}/config.json")
            "${convert} ${private}/config.json ${private}/config.toml"
            "${pkgs.coreutils}/bin/rm ${private}/config.json"
          ];
        # A live restart can run the incoming unit's stop hooks after
        # the last inline credential has been withdrawn.
        ExecStopPost = [
          cleanSettings
          (collect "stop")
        ];
      };
    };
    systemd.services.prune = {
      description = "Release unused containerd closures of ${unit}";
      unitConfig.ConditionPathExistsGlob = "${gcroots}/*-idr-containerd-runtime";
      serviceConfig = top.idr-lib.hardening.service {
        Type = "oneshot";
        DynamicUser = false;
        PrivateNetwork = true;
        RestrictAddressFamilies = ["AF_UNIX"];
        # Read the shim environments and the full delegated cgroup.
        CapabilityBoundingSet = ["CAP_DAC_READ_SEARCH" "CAP_SYS_PTRACE"];
        ProtectControlGroups = true;
        ReadWritePaths = ["${gcroots}"];
        ExecStart = collect "prune";
      };
    };
    systemd.timers.prune = {
      wantedBy = ["timers.target"];
      timerConfig = {
        OnActiveSec = "1h";
        OnUnitActiveSec = "1h";
      };
    };
  };
}
