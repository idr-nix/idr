# A service that uses a Ceph cluster as one of its clients: it peers with the
# cluster on the mesh, and gets a ceph.conf, with the monitors' addresses as
# the cluster shares them, and the client's keyring.
{
  top,
  name,
  cluster,
  client,
}: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  common = import ./options.nix {inherit lib;};
  inherit (systemdPackage.stdenv.hostPlatform) system;
  pkgs = top.inputs.nixpkgs.legacyPackages.${system};
  file = "ceph-${name}.json";
  directory = dirOf config.configData.${file}.path;
  unit = baseNameOf directory;
  runtime = "idr-ceph-${unit}-${name}";
  keyring = config.idr.secrets."ceph-${name}";
  node = lib.getExe (pkgs.runCommand "idr-ceph-node" {
      nativeBuildInputs = [pkgs.makeWrapper];
      meta.mainProgram = "idr-ceph-node";
    } ''
      makeWrapper ${lib.getExe' (pkgs.callPackage ./programs {}) "idr-ceph-node"} $out/bin/idr-ceph-node --prefix PATH : ${lib.makeBinPath [pkgs.iproute2]}
    '');
  own = config.idr.ceph-client.${name};
  attaches = own.rbd.maps != {} || own.mounts != {};
  perInstance = lib.filterAttrs (_: image: image.perInstanceSize != null) own.rbd.maps;
  mesh = config.idr.mesh;
  hostRuntime = "${runtime}-host";
  raw = lib.attrNames (lib.filterAttrs (_: image: image.mount == null) own.rbd.maps);
  rawPaths = map (spec: "/run/${hostRuntime}/rbd/${spec}") raw;
  deviceAllow =
    map (spec: "/dev/${hostRuntime}/${spec} ${
      if lib.hasInfix "@" spec
      then "r"
      else "rw"
    }")
    raw;
  attached = "/run/${hostRuntime}/attach.json";
  paths = map (path: lib.removeSuffix "/" (toString path)) (lib.mapAttrsToList (_: map': map'.mount.path) (lib.filterAttrs (_: map': map'.mount != null) own.rbd.maps) ++ lib.attrNames own.mounts);
  attachData = {
    conf = "/run/${runtime}/ceph.conf";
    inherit (client) entity;
    keyring = keyring.path;
    inherit (cluster) fsid;
    namespace = "/run/idr-mesh-netns/${unit}/namespace";
    runtime = "/run/${hostRuntime}";
    inherit (keyring) group;
    maps =
      lib.mapAttrsToList (spec: map': let
        parts = lib.splitString "/" spec;
        named = lib.splitString "@" (lib.last parts);
      in {
        pool = lib.head parts;
        namespace =
          if lib.length parts == 3
          then lib.elemAt parts 1
          else null;
        image = lib.head named;
        snapshot =
          if lib.length named == 2
          then lib.last named
          else null;
        link = "/run/${hostRuntime}/rbd/${spec}";
        inherit (map') mount;
        # An image with a filesystem is one machine's alone: a second
        # machine that mounted it would corrupt it.
        options = map'.options ++ lib.optional (map'.mount != null || map'.perInstanceSize != null) "exclusive";
        provision =
          if map'.perInstanceSize == null
          then null
          else {
            inherit (mesh) id;
            size = map'.perInstanceSize;
            record = "${mesh.instanceStatePrefix}.rbd-${builtins.substring 0 24 (builtins.hashString "sha256" (builtins.toJSON [name spec]))}.json";
          };
      })
      own.rbd.maps;
    mounts =
      lib.mapAttrsToList (path: mount: {
        inherit path;
        inherit (mount) fs directory options subvolume;
        quota = lib.filterAttrs (_: v: v != null) {
          # CephFS takes 0 for no bound.
          max_bytes =
            if mount.quota.max_bytes == null
            then null
            else if mount.quota.max_bytes == "unlimited"
            then 0
            else common.bytes mount.quota.max_bytes;
          max_files =
            if mount.quota.max_files == "unlimited"
            then 0
            else mount.quota.max_files;
        };
      })
      own.mounts;
  };
  # The cluster's package, where it is of this machine's platform.
  tools =
    if cluster.package.stdenv.hostPlatform.system == system
    then cluster.package
    else pkgs.ceph;
  attachFile = pkgs.writeText "ceph-${name}-attach.json" (builtins.toJSON attachData);
  host = lib.getExe (pkgs.runCommand "idr-ceph-node" {
      nativeBuildInputs = [pkgs.makeWrapper];
      meta.mainProgram = "idr-ceph-node";
    } ''
      makeWrapper ${lib.getExe' (pkgs.callPackage ./programs {}) "idr-ceph-node"} $out/bin/idr-ceph-node --prefix PATH : ${lib.makeBinPath [tools systemdPackage pkgs.util-linux pkgs.coreutils pkgs.kmod pkgs.e2fsprogs pkgs.xfsprogs pkgs.acl pkgs.attr]}
    '');
  # Each setting with a secret value: in ceph.conf, the path of its secret's
  # file, or a placeholder for the value itself.
  secretSettings = lib.mapAttrs (section:
    lib.mapAttrs (option: leaf: let
      suffix = builtins.substring 0 24 (builtins.hashString "sha256" (builtins.toJSON [section option]));
      variable = "IDR_${suffix}";
    in {
      inherit variable;
      name = "ceph-${name}-${suffix}";
      inline = leaf ? secret;
      source = leaf.secret or leaf.secretFile;
      value =
        if leaf ? secret
        then variable
        else config.idr.secrets."ceph-${name}-${suffix}".path;
    }))
  cluster.secretSettings;
  secrets = lib.concatMap lib.attrValues (lib.attrValues secretSettings);
  inline = lib.filter (secret: secret.inline) secrets;
  files = lib.filter (secret: !secret.inline) secrets;
  settings =
    lib.recursiveUpdate {
      global = {
        ms_bind_ipv4 = false;
        ms_bind_ipv6 = true;
        log_to_file = false;
        log_to_stderr = true;
        err_to_stderr = true;
        admin_socket = "";
      };
      ${client.entity}.keyring = keyring.path;
    }
    (lib.recursiveUpdate cluster.settings (lib.mapAttrs (_: lib.mapAttrs (_: secret: secret.value)) secretSettings));
  text = common.toConf settings;
  # ceph.conf with secret values is a secret itself, which a generator makes
  # from the template of its text and placeholders. Each placeholder occurs
  # once, and they are filled in one pass, so that a value never expands
  # another.
  private = inline != [];
  filled = config.idr.secrets."ceph-${name}-conf";
  template = pkgs.writeText "ceph-${name}-conf.json" (builtins.toJSON (map (piece:
    if lib.isString piece
    then {text = piece;}
    else {variable = lib.head piece;})
  (builtins.split "(${lib.concatMapStringsSep "|" (secret: secret.variable) inline})" text)));
  # Ceph reads `#` and `;` as the start of a comment, `\` as an escape, a
  # quote as the start of a quoted value and `$` as a metavariable, of which
  # an empty one is a literal `$`.
  generator = pkgs.writers.writeNu "ceph-conf-secrets" ''
    def main [template: path] {
      let result = open $template | each {|piece|
        if "text" in $piece { return $piece.text }
        let value = $env | get $piece.variable | str replace --regex '\n\z' ""
        if ($value =~ '[\r\n]') {
          error make {msg: "A secret value of ceph.conf is a single line"}
        }
        if ($value =~ '^[\x09-\x0d ]|[\x09-\x0d ]$') {
          error make {msg: "Ceph trims the white space around a value of ceph.conf: give this one as a file"}
        }
        $value | str replace --all '\' '\\' | str replace --all '"' '\"' | str replace --all '$' ('$' + '{}') | str replace --all "'" "\\'" | str replace --all ';' '\;' | str replace --all '#' '\#'
      } | str join
      print --no-newline $result
    }
  '';
  static =
    if private
    then filled.path
    else config.configData."ceph-${name}.conf".path;
  # The secrets that the service reads: ceph.conf with the values, and the
  # files that it names.
  read = lib.optional private filled ++ map (secret: config.idr.secrets.${secret.name}) files;
  targets = map (secret: secret.restartTarget) read;
in {
  _class = "service";
  key = "${toString ./client.nix}#${cluster.meshId}#${name}";

  imports = [(lib.modules.importApply ./client-options.nix top)];

  config = {
    assertions = [
      {
        assertion = client.psk ? source && client.key ? source;
        message = "idr.ceph.clients.${name}.module needs a psk and a key that carry their sources, as the secrets of idr.secrets do: the client's machine provides them too.";
      }
      {
        assertion = lib.all (spec: builtins.match "[A-Za-z0-9][A-Za-z0-9._-]*(/[A-Za-z0-9][A-Za-z0-9._-]*){1,2}(@[A-Za-z0-9][A-Za-z0-9._-]*)?" spec != null) (lib.attrNames own.rbd.maps);
        message = "idr.ceph-client.${name}.rbd.maps: an image is named `<pool>/<image>` or `<pool>/<namespace>/<image>`, with `@<snapshot>` after it for a snapshot.";
      }
      {
        assertion = lib.all (spec: !(lib.hasInfix "@" spec) || own.rbd.maps.${spec}.mount == null) (lib.attrNames own.rbd.maps);
        message = "idr.ceph-client.${name}.rbd.maps: a snapshot is mapped only as a read-only device, without `mount`. To read its filesystem, clone the snapshot with `parent` and map the clone.";
      }
      {
        assertion =
          (perInstance == {} || mesh.instanceName != null)
          && (!lib.isAttrs mesh.instanceName || lib.all (path: path != mesh.instanceName.path && !(lib.hasPrefix "${path}/" mesh.instanceName.path)) paths);
        message = "idr.ceph-client.${name}: store a generated mesh instance name outside the client's mounts. perInstanceSize requires an instance name.";
      }
      {
        # A 128-character image name includes the mesh ID and up to 63
        # characters for the instance name.
        assertion = lib.all (spec: !(lib.hasInfix "@" spec) && lib.stringLength (lib.last (lib.splitString "/" spec)) <= 47) (lib.attrNames perInstance);
        message = "idr.ceph-client.${name}.rbd.maps: perInstanceSize needs a volume name of at most 47 characters and no snapshot.";
      }
    ];

    idr.ceph-client.${name} = {
      inherit (cluster) meshId;
      inherit settings;
      # Pass the selected source through the gateway declaration without
      # making the gateway machine a recipient of any user's S3 key.
      rgwKey = lib.mkIf (lib.hasPrefix "client.rgw." client.entity) (grant: let
        bucket = cluster.rgw.buckets.${grant.bucket} or null;
        # RGW resolves a bare bucket name in the caller's tenant. The
        # cluster uses the owner's tenant (bucketSpec in IDR.Ceph.Apply.Plan).
        tenant = uid: builtins.match "([^$]+)[$].*" uid;
      in
        if bucket != null && tenant bucket.owner == tenant grant.user
        then cluster.rgw.users.${grant.user}.keys.${grant.accessKey} or null
        else null);
      conf = "/run/${runtime}/ceph.conf";
      inherit (client) entity;
      inherit keyring;
      # Of the sections that a program of this entity reads.
      inherit static;
      generation = builtins.hashString "sha256" (builtins.toJSON settings);
      rbd.directory = "/run/${hostRuntime}/rbd";
      rbd.deviceAllow = deviceAllow;
    };

    idr.mesh = {
      instanceName = lib.mkIf (perInstance != {}) (lib.mkDefault {generate = true;});
      peers.${cluster.meshId} = {
        inherit (client) psk;
        dependency = lib.mkIf attaches (lib.mkDefault true);
        shared = ["mons"];
      };
      units = ["ceph-${name}"];
    };

    idr.secrets =
      {"ceph-${name}" = common.keyring client.entity (top.idr-lib.secretSourceOf client.key);}
      // lib.listToAttrs (map (secret: lib.nameValuePair secret.name secret.source) files)
      // lib.optionalAttrs private {
        "ceph-${name}-conf" = {
          secrets = lib.listToAttrs (map (secret: lib.nameValuePair secret.variable secret.source) inline);
          exec = assert lib.all (secret: lib.length (lib.splitString secret.variable text) == 2) inline;
            lib.escapeShellArgs [generator template];
        };
      };

    configData = {
      ${file}.text = builtins.toJSON {
        version = 1;
        inherit (cluster) fsid;
        state = "/var/empty";
        inherit static;
        private_config = private;
        conf = "/run/${runtime}/ceph.conf";
        runtime = "/run/${runtime}";
        mons = {
          declared = cluster.mons;
          local = [];
          value = "/run/idr-mesh/shared/${cluster.meshId}/mons.json";
          stored = "";
          proposal = "";
        };
        roll = {
          stored = "";
          proposal = "";
        };
        stage = "";
        addresses = false;
        daemons = [];
        units = [];
      };
      "ceph-${name}.conf".text = text;
    };

    idr.mountProviders = lib.genAttrs paths (_: {unit = "ceph-${name}-attach";});

    # The service's programs find the cluster, as this client.
    # The service restarts with a new key, and its images and mounts are made
    # again: the kernel keeps the key that it attached them with, which the
    # cluster no longer takes when the kernel next needs it.
    # It reads its secret settings when it starts, too.
    idr.secrets-restarts = [keyring.restartTarget] ++ targets;
    idr.secrets-restarts-units = lib.optionalAttrs attaches {"ceph-${name}-attach" = [keyring.restartTarget];};
    systemd.service = {
      wants = lib.optional attaches "${unit}-ceph-${name}-attach.service";
      # The service stops before its images and mounts are detached, as when
      # a deployment changes them.
      partOf = lib.optional attaches "${unit}-ceph-${name}-attach.service";
      after = ["${unit}-ceph-${name}.service"] ++ lib.optional attaches "${unit}-ceph-${name}-attach.service";
      environment = {
        CEPH_CONF = lib.mkDefault "/run/${runtime}/ceph.conf";
        CEPH_ARGS = lib.mkDefault "--name ${client.entity}";
      };
      serviceConfig = {
        SupplementaryGroups = map (secret: secret.group) read ++ [keyring.group];
        BindPaths = lib.mkIf (raw != []) rawPaths;
        DeviceAllow = lib.mkIf (raw != []) deviceAllow;
        # The service starts with its mounts, or again later.
        ExecStartPre =
          # Once ceph.conf is there, with what the configuration sets in it.
          lib.optional (!own.awaited) "${node} wait ${static} /run/${runtime}/ceph.conf"
          ++ lib.optional attaches "${lib.getExe' pkgs.coreutils "test"} -e /run/${hostRuntime}/attached"
          ++ map (path: "${lib.getExe' pkgs.util-linux "mountpoint"} --quiet ${path}") paths
          ++ map (path: "${lib.getExe' pkgs.coreutils "test"} -b ${path}") rawPaths;
      };
    };

    idr.preset.units."ceph-${name}-attach".enable = false;
    systemd.services =
      {
        "ceph-${name}" = {
          description = "ceph.conf of ${unit} for the Ceph client ${name}";
          wants = lib.optional private filled.restartTarget;
          after = lib.optional private filled.restartTarget;
          serviceConfig =
            {
              ExecStart = "${node} run ${directory}/${file}";
              DynamicUser = true;
              UMask = "0022";
              RuntimeDirectory = runtime;
              RuntimeDirectoryMode = "0755";
              RestrictAddressFamilies = ["AF_UNIX" "AF_NETLINK"];
              Restart = "always";
              RestartSec = 2;
            }
            # ceph.conf with secret values is for the readers of the key.
            // lib.optionalAttrs private {
              Group = keyring.group;
              SupplementaryGroups = [filled.group];
            };
        };
      }
      // lib.optionalAttrs attaches {
        "ceph-${name}-attach" = {
          description = "RBD images and CephFS mounts of ${unit} from the Ceph client ${name}";
          # They go when the service is stopped: its images are then free
          # for the service on another machine.
          unitConfig.StopWhenUnneeded = true;
          requires = ["idr-mesh-netns@${unit}.service"];
          # After the unit that writes ceph.conf, so that it stops before it,
          # and after the keyring only through the service's own target,
          # which never restarts.
          # Keep the mesh registration until the kernel flushes and detaches.
          after = ["idr-mesh-agent.service" "idr-mesh-netns@${unit}.service" "${unit}-ceph-${name}.service" "idr-secrets-for-${unit}.target"];
          wants = ["idr-secrets-for-${unit}.target" "${unit}-ceph-${name}.service"];
          # A deployment restarts it in one job, which reaches the service as
          # a restart: the service's instances take turns and keep their
          # namespace.
          stopIfChanged = false;
          # They live in the namespace: without it, they are taken away. The
          # service's own restarts leave them.
          partOf = ["idr-mesh-netns@${unit}.service"];
          # The kernel's modules of the running system.
          environment.MODULE_DIR = "/run/booted-system/kernel-modules/lib/modules";
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
            # It detaches what it attached, from the copy that it keeps, also
            # after a deployment that changed what the service declares.
            ExecStart =
              lib.optional (perInstance != {}) "${lib.getExe' pkgs.coreutils "install"} -m 0644 ${mesh.sharedDirectory}/host/instance.json /run/${hostRuntime}/instance.json"
              ++ ["${lib.getExe' pkgs.coreutils "install"} -m 0644 ${attachFile} ${attached}" "${host} attach ${attached}"];
            ExecStop = "${host} detach ${attached}";
            # Also what an attachment that failed halfway left.
            ExecStopPost = "${host} detach ${attached}";
            RuntimeDirectory = hostRuntime;
            TimeoutStartSec = 180;
            TimeoutStopSec = 300;
            # A program that waits in the kernel for a cluster out of reach
            # cannot be ended: the unit stops without it.
            KillMode = "process";
            Restart = "on-failure";
            RestartSec = 5;
          };
        };
      };
  };
}
