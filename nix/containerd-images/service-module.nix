top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkOption types;
  pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
  unit = config.systemd.unitName;
  daemon = "${unit}.service";
  c = config.idr.containerd;
  cri = c.cri.enable;
  plugin = "io.containerd.cri.v1.images";
  images = c.settings.plugins.${plugin} or {};
  runtimes = c.settings.plugins."io.containerd.cri.v1.runtime".containerd.runtimes or {};
  pause = pkgs.dockerTools.buildImage {
    name = "idr.invalid/pause";
    config.Entrypoint = ["${pkgs.kubernetes.pause}/bin/pause"];
  };
  pauseRef = "${pause.imageName}:${pause.imageTag}";
  sandbox = images.pinned_images.sandbox or null;
  sharing = c.nixSnapshotter.enable;
  sharedImages = ns: lib.any (image: image ? idrImageClosure) (lib.attrValues (c.images.${ns} or {}));
  # runtime_platforms affects pulls, but container creation uses the
  # handler's snapshotter, falling back to the CRI image plugin.
  usesNix = runtime: let
    name = runtime.snapshotter or "";
  in
    (
      if name == ""
      then images.snapshotter or "overlayfs"
      else name
    )
    == "nix";
  nixHandlers = lib.filterAttrs (_: usesNix) runtimes;
  # remap-ids applies to the whole snapshotter. Leave containerd's fallback
  # in place if even one handler would miss the adapter.
  stockRunc = r: (r.runtime_type or "io.containerd.runc.v2") == "io.containerd.runc.v2" && (r.runtime_path or "") == "";
  nonempty = lib.attrNames (lib.filterAttrs (_: refs: refs != {}) c.images);
  needsTransfer = c.nixSnapshotter.imageService || lib.any sharedImages nonempty;
  required =
    ["images" "namespaces"]
    ++ lib.optionals needsTransfer ["transfer" "streaming"]
    ++ lib.optionals (nonempty != []) [
      "content"
      "diff"
      "leases"
      "snapshots"
    ];
  # The leases API looks up the manager directly. The other APIs look
  # up a named service, and diff loads each configured differ in order.
  backing = id:
    if id == "leases"
    then "io.containerd.lease.v1.manager"
    else if id == "transfer"
    then "io.containerd.transfer.v1.local"
    else if id == "streaming"
    then "io.containerd.streaming.v1.manager"
    else "io.containerd.service.v1.${id}-service";
  differs = c.settings.plugins."io.containerd.service.v1.diff-service".default or ["walking"];
  disabled =
    lib.intersectLists
    (lib.concatMap (id: ["io.containerd.grpc.v1.${id}" (backing id)]) required
      ++ lib.optionals (nonempty != []) (map (id: "io.containerd.differ.v1.${id}") differs)
      ++ map (id: "io.containerd.snapshotter.v1.${id}") (lib.concatMap snapshotters nonempty))
    (c.settings.disabled_plugins or []);
  forCRI = ns: cri && ns == "k8s.io";
  nativeDefault =
    if sharing
    then "nix"
    else "overlayfs";
  snapshotters = ns:
    if forCRI ns
    then
      lib.unique ([(images.snapshotter or "overlayfs")]
        ++ lib.filter (s: s != "") (map (r: r.snapshotter or "") (lib.attrValues runtimes ++ lib.attrValues (images.runtime_platforms or {}))))
    else [(c.imageSnapshotters.${ns} or nativeDefault)];
  prepare = import ./prepare.nix {inherit pkgs;};
  repoDigestTags = lib.mapAttrs (_: archives:
    lib.attrNames (lib.filterAttrs (_: archive: archive.idrWithRepoDigest or false) archives))
  c.images;
  inventory = pkgs.writeText "containerd-images.json" (builtins.toJSON {
    inherit cri;
    inherit (c.paths) socket;
    inherit (c) imageServiceEndpoint;
    roots =
      if sharing
      then "${c.paths.root}/io.containerd.snapshotter.v1.nix/gcroots"
      else null;
    sandbox =
      if cri
      then sandbox
      else null;
    pinned = lib.optionals cri (lib.attrValues images.pinned_images);
    namespaces =
      lib.mapAttrs (ns: archives: {
        cri = forCRI ns;
        repoDigestTags = repoDigestTags.${ns};
        snapshotters = snapshotters ns;
        images = lib.mapAttrs prepare archives;
      })
      c.images;
  });
  install = pkgs.writers.writeNu "containerd-images" (builtins.readFile ./install.nu);

  # CRI normalizes references before lookup. Require an explicit registry
  # and version so that native lookup and CRI lookup use the same name.
  label = "[a-z0-9]([a-z0-9-]*[a-z0-9])?";
  host = "((localhost|${label}([.]${label})+|[[][0-9a-f:]+[]])(:[0-9]+)?|${label}:[0-9]+)";
  component = "[a-z0-9]+(([.]|__?|-+)[a-z0-9]+)*";
  version = "(:[a-zA-Z0-9_][a-zA-Z0-9_.-]{0,127}|@sha256:[0-9a-f]{64})";
  validRef = ref:
    builtins.match "${host}/${component}(/${component})*${version}" ref
    != null
    && !(lib.hasPrefix "idr.invalid/import/" ref)
    && !(lib.hasPrefix "index.docker.io/" ref)
    && !(lib.hasPrefix "docker.io/" ref && builtins.match "docker.io/[^/]+" ref != null);
in {
  _class = "service";
  imports = [({config, ...}: import ./snapshotter.nix {inherit config lib pkgs top needsTransfer;})];
  key = toString ./service-module.nix;
  options.idr.containerd = {
    nixSnapshotter.hostHandlers = mkOption {
      internal = true;
      readOnly = true;
      type = types.listOf types.str;
      description = "CRI handlers for which the runc adapter maps Nix snapshots on the host.";
    };
    images = mkOption {
      type = types.attrsOf (types.attrsOf types.package);
      default = {};
      description = ''
        OCI or Docker image archives by containerd namespace and fully
        qualified, immutable reference. CRI uses `k8s.io` and supplies a
        local pause image unless you set another sandbox reference.
        Wrap a CRI application tag's archive in `containerdImages.withRepoDigest`
        to preload its repository digest too.
      '';
    };
    imageSnapshotters = mkOption {
      type = types.attrsOf types.nonEmptyStr;
      default = {};
      description = "Snapshotter by native containerd namespace. Defaults to nix with store sharing and overlayfs otherwise. CRI uses the snapshotters in its own settings.";
    };
    imagesReadyUnit = mkOption {
      type = types.str;
      readOnly = true;
      default = "${unit}-images.service";
      defaultText = lib.literalMD "The full service name followed by `-images.service`.";
      description = "Oneshot unit that succeeds after all declared images are ready.";
    };
  };

  config = {
    idr.containerd.nixSnapshotter.hostHandlers =
      lib.optionals (sharing && cri && c.isolation == null && lib.all stockRunc (lib.attrValues nixHandlers))
      (lib.attrNames nixHandlers);
    idr.containerd.settings = lib.mkIf cri {
      plugins.${plugin}.pinned_images.sandbox = lib.mkDefault pauseRef;
    };
    idr.containerd.images = lib.mkIf (cri && sandbox == pauseRef) {
      "k8s.io".${pauseRef} = pause;
    };
    assertions =
      [
        {
          assertion = lib.all (ns: !sharedImages ns || (sharing && (forCRI ns || snapshotters ns == ["nix"]))) nonempty;
          message = "containerd-images (${unit}): shared images require nixSnapshotter.enable and native clients must use the nix snapshotter.";
        }
        {
          assertion = !cri || !(c.nixSnapshotter.imageService || sharedImages "k8s.io") || nixHandlers != {};
          message = "containerd-images (${unit}): shared CRI images require a runtime handler using the nix snapshotter.";
        }
        {
          assertion = disabled == [];
          message = "containerd-images (${unit}): disabled_plugins includes required image plugins ${lib.concatStringsSep ", " disabled}.";
        }
        {
          assertion = !cri || (lib.isString sandbox && c.images ? "k8s.io".${sandbox});
          message = "containerd-images (${unit}): supply an archive for the configured sandbox in images.\"k8s.io\".";
        }
        {
          assertion = lib.all (ns:
            lib.all (ref:
              forCRI ns && !lib.hasInfix "@" ref && !(lib.elem ref (lib.attrValues images.pinned_images)))
            repoDigestTags.${ns})
          nonempty;
          message = "containerd-images (${unit}): withRepoDigest requires a tag in the CRI namespace outside pinned_images.";
        }
        {
          assertion = !cri || !(c.imageSnapshotters ? "k8s.io");
          message = "containerd-images (${unit}): set the CRI snapshotter in settings.plugins.\"${plugin}\".snapshotter.";
        }
      ]
      ++ lib.mapAttrsToList (ns: refs: {
        assertion = builtins.stringLength ns <= 76 && builtins.match "[a-zA-Z0-9]+([._-][a-zA-Z0-9]+)*" ns != null && lib.all validRef (lib.attrNames refs);
        message = "containerd-images (${unit}): use a valid containerd namespace and full registry/repository:tag or registry/repository@sha256:digest references in images.${ns}.";
      })
      c.images;

    idr.telemetry.alerts.idr-containerd-images = {
      language = "logql";
      rules.IdrContainerdImageImportCost = lib.mapAttrsRecursive (_: lib.mkDefault) {
        expr = ''sum by (machine, source) (count_over_time({source="${unit}"} |= "idr-containerd-images" | json | event="idr-containerd-images" | seconds > 180 or cpu_seconds > 60 | __error__="" [5m])) > 0'';
        annotations.summary = "Importing images for {{ $labels.source }} on {{ $labels.machine }} took over three minutes or used over a minute of CPU in the importer and its clients.";
      };
    };

    systemd.services.images = {
      description = "Prepare local images for ${unit}";
      wantedBy = [daemon];
      bindsTo = [daemon];
      after = [daemon];
      path = [c.package] ++ lib.optional cri pkgs.cri-tools;
      serviceConfig =
        # The worker's root owns a runtime in a user namespace and answers this
        # client, which is host root. Show it no device and no other socket.
        lib.optionalAttrs (c.isolation != null) (let
          helper = import ../kubernetes-node/root-helper.nix top;
        in
          helper
          // {
            TemporaryFileSystem = helper.TemporaryFileSystem ++ ["/run:ro"];
            InaccessiblePaths = ["-/nix/var/nix/daemon-socket"];
            BindReadOnlyPaths = lib.unique (map (socket: dirOf (lib.removePrefix "unix://" socket)) [c.paths.socket c.imageServiceEndpoint]);
          })
        // {
          Type = "oneshot";
          RemainAfterExit = true;
          TimeoutStartSec = lib.mkDefault "15min";
          ExecStart = "${install} ${inventory}";
          # The runtime socket grants root access. Keep its permissions private.
          User = "root";
          PrivateNetwork = true;
          RestrictAddressFamilies = ["AF_UNIX"];
          ProtectSystem = "strict";
          ProtectHome = true;
          NoNewPrivileges = true;
          CapabilityBoundingSet =
            if c.isolation == null
            then ""
            else "CAP_DAC_OVERRIDE";
        };
    };
  };
}
