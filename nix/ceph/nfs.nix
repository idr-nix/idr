# An NFS server for CephFS and RGW: NFS-Ganesha as a mesh service of its own
# that is a client of the cluster. `settings` is ganesha.conf, by its blocks.
top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkOption types;
  inherit (top.idr-lib) isSecret;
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
  exported = lib.unique (lib.concatMap (export:
    assert lib.assertMsg (!(isSecret (export.FSAL.Name or null) || isSecret (export.FSAL.Filesystem or null)))
    "idr.ceph-nfs needs literal FSAL.Name and FSAL.Filesystem to wait for the exported filesystems.";
      lib.optional ((export.FSAL.Name or "") == "CEPH" && export ? FSAL.Filesystem) export.FSAL.Filesystem)
  (lib.toList (cfg.settings.EXPORT or [])));
  conf = config.configData."ganesha.conf";
  unit = baseNameOf (dirOf conf.path);
  state = "idr-ceph-nfs-${unit}";
  # Never a client's directory `idr-ceph-<service>-<client>`.
  runtime = "idr-ganesha-${unit}";

  scalar = types.oneOf [types.bool types.int types.str top.idr-lib.types.settingsSecret];
  # A block's parameters, its blocks, and blocks that repeat, as lists.
  item = types.either scalar block;
  block = types.attrsOf (types.either item (types.listOf item) // {description = "ganesha.conf value";});
  isBlock = v: lib.isAttrs v && !(isSecret v);
  quoted = v:
    if isSecret v
    then v
    else if lib.isBool v
    then lib.boolToString v
    else if lib.isInt v
    then toString v
    else if lib.isString v
    then "\"${lib.replaceStrings ["\\" "\""] ["\\\\" "\\\""] v}\""
    else throw "idr.ceph-nfs.settings cannot mix parameters and blocks in a list.";
  render = indent: name: v:
    assert lib.assertMsg (lib.toLower (lib.trim name) != "secret_access_key" || isSecret v)
    "idr.ceph-nfs.settings requires a secret for Secret_Access_Key.";
      if isBlock v
      then ["${indent}${name} {\n" (renderBlock "${indent}  " v) "${indent}}\n"]
      else if lib.isList v && lib.all isBlock v && v != []
      then map (render indent name) v
      else [
        "${indent}${name} = "
        (lib.imap0 (i: value: lib.optional (i > 0) ", " ++ [(quoted value)]) (lib.toList v))
        ";\n"
      ];
  renderBlock = indent: lib.mapAttrsToList (render indent);
  strings = v:
    if lib.isString v
    then [v]
    else if lib.isList v
    then lib.concatMap strings v
    else if isBlock v
    then lib.attrNames v ++ lib.concatMap strings (lib.attrValues v)
    else [];

  # Keep credentials separate from literal text, so a value can never
  # substitute another credential or supply Ganesha syntax.
  pieces = lib.flatten (renderBlock "" cfg.settings);
  secrets = lib.unique (lib.filter isSecret pieces);
  private = secrets != [];
  credential = secret: "ganesha-${top.idr-lib.shortHash 16 (toString secret.path)}";
  file =
    if private
    then "/run/${runtime}/ganesha.conf"
    else conf.path;
  fill = pkgs.writers.writeNu "ganesha-conf" ''
    def main [template: path, output: path] {
      let result = open --raw $template | from json | each {|piece|
        if ($piece | describe) == "string" { return $piece }
        let value = open --raw ($env.CREDENTIALS_DIRECTORY | path join $piece.credential) | decode utf-8 | str replace --regex '\n\z' ""
        if ($value =~ '[\r\n\x00]') {
          error make {msg: "A secret value of ganesha.conf must be a single line of text"}
        }
        '"' + ($value | str replace --all '\' '\\' | str replace --all '"' '\"') + '"'
      } | str join
      $result | save --force $output
    }
  '';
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
                User_Id = "nfs-a";
              };
            }
          ];
        }
      '';
      description = ''
        ganesha.conf, by its blocks: a block's parameters and blocks as
        attributes, blocks that repeat, as `EXPORT`, as lists. A
        `settingsSecret` supplies a single line of text at runtime.
        Give `Secret_Access_Key` this way. idr serves
        NFSv4 only, without the port mapper, and points the Ceph FSAL at the
        service's ceph.conf. Each CephFS export names the client's entity
        without `client.` in `User_Id`.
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

    configData."ganesha.conf".text =
      if private
      then builtins.toJSON (top.idr-lib.mapSettingsSecrets (secret: {credential = credential secret;}) pieces)
      else lib.concatStrings pieces;
    idr.secrets-used = secrets;
    idr.secrets-restarts = map (secret: secret.restartTarget) secrets;

    # Ganesha reads its exports when it starts, and keeps none that the
    # cluster does not serve it then.
    idr.ceph-client.${cfg.client}.awaited = true;
    process.argv =
      [node "await" client.static client.conf client.entity "key"]
      ++ lib.concatMap (fs: ["filesystem" fs]) exported
      ++ ["--" (lib.getExe' cfg.package "ganesha.nfsd") "-F" "-x" "-L" "STDERR" "-f" file "-p" "/run/${runtime}/ganesha.pid"];

    systemd.service = {
      description = "NFS server of ${unit} for Ceph";
      # Ganesha reads its configuration when it starts.
      restartTriggers = [conf.text client.generation];
      serviceConfig = {
        LoadCredential = map (secret: "${credential secret}:${secret.path}") secrets;
        ExecStartPre = lib.optional private "${fill} ${conf.path} ${file}";
        # The recovery directory can itself be a mount. DynamicUser would
        # try to rename it into /var/lib/private on upgrade.
        DynamicUser = false;
        User = cfg.user;
        Group = cfg.group;
        # The Ceph FSAL passes client credentials directly to libcephfs.
        # PR_SET_IO_FLUSHER needs CAP_SYS_RESOURCE in the host user namespace
        # to prevent deadlocks on local mounts. Ganesha then calls capset.
        AmbientCapabilities = ["CAP_SYS_RESOURCE"];
        SystemCallFilter = config.idr.preset.systemCallFilter ++ ["capset"];
        # Ganesha clears its umask at startup.
        StateDirectory = state;
        StateDirectoryMode = "0700";
        RuntimeDirectory = runtime;
        RuntimeDirectoryMode = "0700";
        LimitNOFILE = 1048576;
        RestrictAddressFamilies = ["AF_UNIX" "AF_INET" "AF_INET6" "AF_NETLINK"];
        Restart = "always";
        RestartSec = 5;
      };
    };
  };
}
