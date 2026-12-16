# An NFS server for CephFS and RGW: NFS-Ganesha as a mesh service of its own
# that is a client of the cluster. `settings` is ganesha.conf, by its blocks.
top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkOption types;
  cfg = config.idr.ceph-nfs;
  inherit (systemdPackage.stdenv.hostPlatform) system;
  pkgs = top.inputs.nixpkgs.legacyPackages.${system};
  client = config.idr.ceph-client.${cfg.client};
  node = lib.getExe (pkgs.runCommand "idr-ceph-node" {
      nativeBuildInputs = [pkgs.makeWrapper];
      meta.mainProgram = "idr-ceph-node";
    } ''
      makeWrapper ${lib.getExe' (pkgs.callPackage ./programs {}) "idr-ceph-node"} $out/bin/idr-ceph-node --prefix PATH : ${lib.makeBinPath [pkgs.ceph]}
    '');
  # The filesystems of the exports.
  exported = lib.unique (lib.concatMap (export: lib.optional ((export.FSAL.Name or "") == "CEPH" && export ? FSAL.Filesystem) export.FSAL.Filesystem) (lib.toList (cfg.settings.EXPORT or [])));
  directory = dirOf config.configData."ganesha.conf".path;
  unit = baseNameOf directory;
  state = "idr-ceph-nfs-${unit}";

  scalar = types.oneOf [types.bool types.int types.str];
  # A block's parameters, its blocks, and blocks that repeat, as lists.
  block = types.attrsOf (types.oneOf [scalar (types.listOf scalar) (types.listOf block) block] // {description = "ganesha.conf value";});
  quoted = v:
    if lib.isBool v
    then lib.boolToString v
    else if lib.isInt v
    then toString v
    else "\"${lib.replaceStrings ["\\" "\""] ["\\\\" "\\\""] v}\"";
  render = indent: name: v:
    if lib.isAttrs v
    then "${indent}${name} {\n${renderBlock "${indent}  " v}${indent}}\n"
    else if lib.isList v && lib.all lib.isAttrs v && v != []
    then lib.concatMapStrings (render indent name) v
    else if lib.isList v
    then "${indent}${name} = ${lib.concatMapStringsSep ", " quoted v};\n"
    else "${indent}${name} = ${quoted v};\n";
  renderBlock = indent: attrs: lib.concatStrings (lib.mapAttrsToList (render indent) attrs);
  strings = v:
    if lib.isString v
    then [v]
    else if lib.isList v
    then lib.concatMap strings v
    else if lib.isAttrs v
    then lib.attrNames v ++ lib.concatMap strings (lib.attrValues v)
    else [];
in {
  _class = "service";
  key = toString ./nfs.nix;
  imports = [top.self.modules.service.preset (lib.modules.importApply ./client-options.nix top)];

  options.idr.ceph-nfs = {
    user = mkOption {
      type = types.nonEmptyStr;
      description = "Local system user that runs Ganesha and owns its recovery directory.";
    };
    group = mkOption {
      type = types.nonEmptyStr;
      description = "Local group under which Ganesha runs.";
    };
    client = mkOption {
      type = types.str;
      example = "nfs-a";
      description = "The cluster's client that this server is: the name of the `clients.<name>.module` that the service imports.";
    };
    package = mkOption {
      type = types.package;
      default = pkgs.nfs-ganesha.override {
        useCeph = true;
        useDbus = false;
      };
      defaultText = lib.literalExpression "pkgs.nfs-ganesha.override {useCeph = true; useDbus = false;}";
      description = "The NFS-Ganesha package, built with Ceph.";
    };
    settings = mkOption {
      type = types.attrsOf (types.either block (types.listOf block));
      default = {};
      example = lib.literalExpression ''
        {
          EXPORT = [
            {
              Export_ID = 1;
              Path = "/";
              Pseudo = "/data";
              Access_Type = "RW";
              Squash = "No_Root_Squash";
              FSAL = {
                Name = "CEPH";
                Filesystem = "data";
              };
            }
          ];
        }
      '';
      description = ''
        ganesha.conf, by its blocks: a block's parameters and blocks as
        attributes, blocks that repeat, as `EXPORT`, as lists. idr serves
        NFSv4 only, without the port mapper, and points the Ceph FSAL at the
        service's ceph.conf and entity.
      '';
    };
  };

  config = {
    assertions = [
      {
        assertion = lib.all (text: !(lib.hasInfix "\n" text)) (strings cfg.settings);
        message = "idr.ceph-nfs.settings: names and values are single lines.";
      }
    ];

    idr.ceph-nfs.settings = {
      NFS_CORE_PARAM = {
        Protocols = lib.mkDefault "4";
        Enable_NLM = lib.mkDefault false;
        Enable_RQUOTA = lib.mkDefault false;
        Enable_UDP = lib.mkDefault false;
      };
      NFSv4.RecoveryRoot = lib.mkDefault "/var/lib/${state}";
      CEPH.Ceph_Conf = lib.mkDefault client.conf;
    };

    configData."ganesha.conf".text = renderBlock "" cfg.settings;

    process.argv = [node "await" client.static client.conf (lib.getExe' cfg.package "ganesha.nfsd") "-F" "-x" "-L" "STDERR" "-f" "${directory}/ganesha.conf" "-p" "/run/${state}/ganesha.pid"];

    systemd.service = {
      description = "NFS server of ${unit} for Ceph";
      # Ganesha reads its configuration when it starts.
      restartTriggers = [config.configData."ganesha.conf".text client.generation];
      serviceConfig = {
        # The recovery directory can itself be a mount. DynamicUser would
        # try to rename it into /var/lib/private on upgrade.
        DynamicUser = false;
        User = cfg.user;
        Group = cfg.group;
        # The Ceph FSAL passes client credentials directly to libcephfs.
        # PR_SET_IO_FLUSHER needs CAP_SYS_RESOURCE in the host user namespace
        # to prevent deadlocks on local mounts. Ganesha then calls capset.
        AmbientCapabilities = ["CAP_SYS_RESOURCE"];
        SystemCallFilter = (import ../systemd/service-syscalls.nix) ++ ["capset"];
        # Ganesha clears its umask at startup.
        StateDirectory = state;
        StateDirectoryMode = "0700";
        RuntimeDirectory = state;
        RuntimeDirectoryMode = "0700";
        # Ganesha reads its exports when it starts, and keeps none that the
        # cluster does not serve it then.
        ExecStartPre = [(lib.escapeShellArgs ([node "ready" client.conf client.entity] ++ exported))];
        # A start that waits too long is tried again.
        TimeoutStartSec = 300;
        LimitNOFILE = 1048576;
        RestrictAddressFamilies = ["AF_UNIX" "AF_INET" "AF_INET6" "AF_NETLINK"];
        Restart = "always";
        RestartSec = 5;
      };
    };
  };
}
