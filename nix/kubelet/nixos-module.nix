top: {
  config,
  lib,
  options,
  pkgs,
  ...
}: let
  # Impermanence defines mounts, which participate in the systemd unit
  # graph. Derive persistent paths solely from service declarations.
  persist = config.idr.preset.impermanence.persistDir or "/persist";
  declared = top.idr-lib.concatMapServices (unit: service:
    lib.optional (service.idr ? kubelet) {
      inherit unit;
      local = service.idr ? local-pods;
      runtime = service.services.runtime.systemd.unitName;
      runtimeSlice = service.services.runtime.idr.slice.name;
      inherit (service.idr) slice kubelet;
      state = service.idr.stateDirectories.default;
      mapping = service.idr.dataDirs.default.path or null;
      restarts = service.idr.secrets-restarts;
    })
  config.system.services;
  instances = lib.filter (i: config.systemd.services.${i.unit}.enable or false) declared;
  locals = lib.filter (i: i.local) declared;
  localDirs = map (i: "/var/lib/idr-local-data/${i.unit}") locals;
  # The generic drain guard skips inactive daemons. A stopped local
  # runtime can still have surviving tasks and cannot prove the CRI empty.
  pairs =
    map (i: {
      producer = "${i.unit}.service";
      runtime = "${i.runtime}.service";
    })
    locals;
  localCheck = pkgs.writers.writeNu "local-pods-preflight" ''
    def main [incoming: path] {
      let old = open /run/current-system/etc/idr-service-drain.json
      let new = open --raw $incoming | from json
      if $old.version != 1 or $new.version != 1 { error make {msg: "Unknown drain inventory"} }
      for pair in ('${builtins.toJSON pairs}' | from json) {
        let changed = [$pair.producer $pair.runtime] | any {|unit|
          ($old.state | get $unit).fingerprint != ($new.state | get --optional $unit | get --optional fingerprint)
        }
        if $changed {
          if (^${config.systemd.package}/bin/systemctl is-active --quiet $pair.runtime | complete).exit_code != 0 {
            error make {msg: $"($pair.runtime) is not running, so nothing can tell whether its Pods are gone. Start it, or deploy this change with --boot and reboot."}
          }
          let check = ($old.state | get $pair.runtime).check
          let program = $check | first
          ^$program ...($check | skip 1)
        }
      }
    }
  '';
  identityFiles = lib.partition (i: i.kubelet.identityFile != null) (lib.filter (i: !i.local) instances);
  disjoint = get: separator: what: {
    assertion = lib.all (i:
      lib.all (j:
        i.unit == j.unit || !lib.hasPrefix "${get i}${separator}" "${get j}${separator}")
      instances)
    instances;
    message = "Kubelets on the machine need disjoint ${what}.";
  };
  sliceLimits = slice: let
    parts = lib.splitString "-" slice;
  in
    lib.imap1 (n: _:
      lib.filterAttrs (key: _: lib.elem key ["MemoryMax" "CPUQuota" "AllowedCPUs"])
      (config.systemd.slices.${lib.concatStringsSep "-" (lib.take n parts)}.sliceConfig or {}))
    parts;
  contains = a: b: lib.hasPrefix "${a}/" "${b}/";
  canonical = path:
    if contains "/var/run" path
    then lib.removePrefix "/var" path
    else if (config.idr.preset.impermanence.enable or false) && contains "${persist}/var/log" path
    then lib.removePrefix persist path
    else path;
  socket = i: canonical (lib.removePrefix "unix://" (i.kubelet.settings.containerRuntimeEndpoint or ""));
  identity = i: let
    server = lib.removeSuffix "/" (lib.removePrefix "https://" i.kubelet.credentials.api.server);
    parts = lib.splitString "/" server;
  in [(lib.removeSuffix ":443" (lib.toLower (lib.head parts))) (lib.tail parts) i.kubelet.nodeName];
  # evictPodLogsDirectories recursively removes everything it does not
  # recognise. Include other workers and the backing paths of bind mounts.
  protected =
    ["/var/lib/kubelet" "/var/lib/idr-kubelet" "/run/idr-kubelet" "/var/log/containers"]
    ++ localDirs
    ++ lib.concatMap (i: [
      "/var/log/idr-kubelet/${i.unit}/containers"
      (
        if i.mapping == null
        then "${persist}${i.state}"
        else canonical i.mapping
      )
    ])
    declared;
  # fsnotify watches the target inodes, not the /run/secrets symlink.
  # With pruning disabled or delayed there is no removal event on rotation.
  retained = i:
    lib.optionals (!i.local) (lib.concatMap (s:
      lib.optional ((s.source.sopsFile or null) != null && !lib.elem s.restartTarget i.restarts) {
        service = i.unit;
        target = s.restartTarget;
      }) (top.idr-lib.kubernetes.leafSecrets i.kubelet.credentials.serving));
in {
  config = lib.mkMerge [
    (lib.optionalAttrs (options.environment ? persistence) {
      environment.persistence = lib.mkIf ((config.idr.preset.impermanence.enable or false) && declared != []) {
        ${persist}.directories =
          map (i: {
            directory = i.state;
            user = "root";
            group = "root";
            mode = i.kubelet.stateMode;
          }) (lib.filter (i: i.mapping == null) declared)
          ++ localDirs;
      };
    })
    (lib.optionalAttrs (options.idr ? secrets-restarts) {
      idr.secrets-restarts = lib.mkIf ((config.sops.keepGenerations or 1) != 1) (lib.concatMap retained declared);
    })
    {
      idr.network.namespaces = lib.genAttrs (map (i: i.unit) locals) (_: {
        nftables.tables.local_only.content = ''
          chain input { type filter hook input priority filter; policy drop; iifname "lo" accept; }
          chain output { type filter hook output priority filter; policy drop; oifname "lo" accept; }
          chain forward { type filter hook forward priority filter; policy drop; }
        '';
      });
      environment.etc = lib.mkIf (locals != []) {
        "idr-local-pods-check".source = localCheck;
      };
      # Run the outgoing check even when the last instance is removed. After a
      # reboot no Pod runs, and the start of kubelet removes the old sandboxes.
      system.preSwitchChecks.idr-local-pods = ''
        if [ "$2" != boot ] && [ -e /run/current-system/etc/idr-local-pods-check ]; then
          /run/current-system/etc/idr-local-pods-check ${config.environment.etc."idr-service-drain.json".source}
        fi
      '';
      systemd.tmpfiles.rules = map (path: "d ${path} 0700 root root -") localDirs;
      system.checks = lib.filter (check: check != null) (map (i: i.kubelet.budgetCheck) instances);
      systemd.services = lib.listToAttrs (map (i:
        lib.nameValuePair i.unit {
          # cAdvisor runs zfs list when /dev/zfs exists.
          path = lib.optional config.boot.zfs.enabled config.boot.zfs.package;
          # Kubelet subtracts what the slices withhold only when it starts.
          restartTriggers = [(builtins.toJSON (sliceLimits i.slice.name))];
        })
      declared);
      assertions =
        [
          (disjoint (i: i.slice.name) "-" "worker slices")
          (disjoint (i: canonical i.kubelet.paths.podLogsDir) "/" "Pod log directories")
          {
            assertion = lib.allUnique (map socket instances);
            message = "Each kubelet on the machine needs its own CRI endpoint.";
          }
          {
            assertion = lib.allUnique (map identity identityFiles.wrong);
            message = "Kubelets using the same API endpoint need distinct Node names.";
          }
          {
            assertion = lib.allUnique (map (i: canonical i.kubelet.identityFile) identityFiles.right);
            message = "Each kubelet using identityFile needs its own worker's identity file.";
          }
        ]
        ++ map (i: let
          runtime = config.systemd.services.${i.runtime};
          namespace = "/run/idr-network/namespaces/${i.unit}/namespace";
          producer = config.systemd.services.${i.unit};
        in {
          assertion =
            producer.enable
            && runtime.enable
            && (producer.serviceConfig.NetworkNamespacePath or null) == namespace
            && (runtime.serviceConfig.NetworkNamespacePath or null) == namespace
            && i.runtimeSlice == i.slice.name;
          message = "Keep local-pods ${i.unit} and its runtime enabled in their dedicated namespace and slice. Withdraw Pods before removing both services.";
        })
        locals
        ++ lib.concatMap (i: let
          logs = canonical i.kubelet.paths.podLogsDir;
          file = i.kubelet.identityFile;
        in [
          {
            assertion = file == null || !lib.any (path: contains path (canonical file)) (protected ++ map (peer: canonical peer.kubelet.paths.podLogsDir) instances);
            message = "kubelet ${i.unit} needs identityFile outside kubelet state, runtime and log directories.";
          }
          {
            assertion = !lib.any (path: contains path logs || contains logs path) protected;
            message = "kubelet ${i.unit} needs a dedicated podLogsDir outside worker state and shared mounts.";
          }
          {
            assertion = config.systemd.services.${i.unit}.serviceConfig.Slice or null == "${i.slice.name}.slice";
            message = "kubelet ${i.unit} must run in its declared slice ${i.slice.name}.slice.";
          }
        ])
        instances;
    }
  ];
}
