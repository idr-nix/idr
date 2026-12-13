{
  top,
  lib,
  pkgs,
}: let
  inherit (lib) types mkOption;
  secret = top.idr-lib.types.secret;
  settingSecrets = instance: lib.filter top.idr-lib.isSecret (lib.attrValues instance.settings);
  # toString would write false as the empty string, which etcd reads as unset.
  render = value:
    if top.idr-lib.isSecret value
    then toString value.path
    else lib.generators.mkValueStringDefault {} value;
  defaults = instance: {
    auto-compaction-retention = instance.autoCompactionRetention;
    quota-backend-bytes = toString instance.quotaBackendBytes;
    initial-cluster-token = instance.clusterToken;
    initial-cluster-state = instance.initialClusterState;
  };
  options = {
    package = lib.mkPackageOption pkgs "etcd" {};
    autoCompactionRetention = mkOption {
      type = types.str;
      default = "24h";
      description = "Revision history retention; 0 disables automatic compaction.";
    };
    quotaBackendBytes = mkOption {
      type = types.ints.positive;
      default = 8 * 1024 * 1024 * 1024;
      defaultText = "8 GiB";
      description = "Size of the member's database, in bytes, at which etcd stops accepting writes. etcd recommends at most 8 GiB.";
    };
    settings = mkOption {
      type = types.attrsOf (types.oneOf [types.bool types.int types.str secret]);
      default = {};
      example = lib.literalExpression ''
        {
          heartbeat-interval = 250;
          election-timeout = 2500;
        }
      '';
      description = ''
        etcd's own options by their command-line names, without the
        leading `--`. A setting replaces the module's default for
        the same option. An option that takes a file also takes a
        secret, whose path etcd gets; a change of it restarts the
        member.
      '';
    };
    clusterToken = mkOption {
      type = types.str;
      description = "Bootstrap token shared by all members of this cluster.";
    };
    initialClusterState = mkOption {
      type = types.enum ["new" "existing"];
      default = "new";
      description = "Whether an uninitialized member bootstraps a new cluster or joins an existing one.";
    };
  };
in {
  inherit render options;
  # The service option reference loads both kinds of member together.
  serviceOptions = {
    key = toString ./member.nix;
    options.idr.etcd =
      options
      // {
        # Explicit mesh membership needs an explicit bootstrap decision.
        initialClusterState = removeAttrs options.initialClusterState ["default"];
      };
  };

  service = {
    owned,
    groups ? [],
    launcher ? [],
  }: {config, ...}: let
    instance = config.idr.etcd;
    unit = config.systemd.unitName;
    secrets = settingSecrets instance;
    # config-file makes etcd ignore its environment. Discovery and forced
    # recovery would replace the declared cluster.
    refused =
      lib.filter (key: builtins.match "[a-z][a-z0-9-]*" key == null || (defaults instance // owned) ? ${key} || lib.elem key ["config-file" "force-new-cluster" "discovery"] || lib.hasPrefix "discovery-" key) (lib.attrNames instance.settings);

    environment = lib.mapAttrs' (key: lib.nameValuePair "ETCD_${lib.toUpper (lib.replaceStrings ["-"] ["_"] key)}") (
      {
        feature-gates = "InitialCorruptCheck=true";
        auto-compaction-mode = "periodic";
        watch-progress-notify-interval = "5s";
      }
      // lib.mapAttrs (_: render) instance.settings
      // defaults instance // owned
    );

    # Unknown environment variables only warn. Parse the flags at build time.
    checks =
      lib.optional (instance.settings != {} && pkgs.stdenv.buildPlatform.canExecute pkgs.stdenv.hostPlatform)
      (pkgs.runCommand "idr-etcd-settings" {} "${lib.escapeShellArgs (["${instance.package}/bin/etcd"] ++ lib.mapAttrsToList (key: value: "--${key}=${render value}") instance.settings ++ ["--version"])} > $out");
  in {
    assertions = [
      {
        assertion = refused == [];
        message = "etcd ${unit} has invalid or module-managed settings: ${lib.concatStringsSep ", " refused}.";
      }
    ];
    idr.secrets-used = secrets;
    idr.secrets-restarts = lib.unique (map (secret: secret.restartTarget) secrets);
    process.argv = launcher ++ ["${instance.package}/bin/etcd"];
    systemd.service = {
      # A null setting is reserved for the launcher to fill at runtime.
      environment = lib.filterAttrs (_: value: value != null) environment;
      restartTriggers = checks;
      serviceConfig = {
        SupplementaryGroups = lib.unique (groups ++ map (secret: secret.group) secrets);
        Type = "notify";
        Restart = "on-failure";
        RestartSec = "5s";
        TimeoutStartSec = "300s";
        LimitNOFILE = lib.mkDefault 40000;
        DynamicUser = true;
        StateDirectory = unit;
        StateDirectoryMode = "0700";
        IOSchedulingClass = "best-effort";
        IOSchedulingPriority = 2;
      };
    };
  };
}
