top: {
  config,
  lib,
  options,
  systemdPackage,
  ...
}: let
  inherit (lib) types mkOption;
  pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
  secret = top.idr-lib.types.secret;
  cfg = config.idr.etcd;
  unit = config.systemd.unitName;
  modes = lib.genAttrs ["host" "mesh"] (mode: import ./${mode}.nix {inherit top lib pkgs config;});
  # The options and settings of the member that depend on its mode.
  member = modes.${cfg.mode};
  misplaced = let
    other = removeAttrs modes [cfg.mode];
    declared = lib.concatMap (mode: lib.attrNames (removeAttrs mode.options ["address" "ipv6Prefix"])) (lib.attrValues other);
  in
    lib.filter (name: lib.any (option: option.highestPrio < (lib.mkOptionDefault null).priority) (lib.collect lib.isOption options.idr.etcd.${name})) declared;
  secrets = lib.filter top.idr-lib.isSecret (lib.attrValues cfg.settings);
  metrics = import ./metrics.nix lib;
  # The collector reads etcd's own metrics from the member's loopback
  # listener, since the client endpoint may require a client certificate. A
  # host member that idr.etcd.enable turns off joins no namespace: a scrape
  # would then reach an unrelated listener on the host's loopback.
  metricsURL = metrics.local cfg;
  collecting = config.idr.telemetry.collecting && (cfg.mode != "host" || config.idr.network.join != null);
  # toString would write false as the empty string, which etcd reads as unset.
  render = value:
    if top.idr-lib.isSecret value
    then toString value.path
    else lib.generators.mkValueStringDefault {} value;
  managed =
    {
      auto-compaction-retention = cfg.autoCompactionRetention;
      quota-backend-bytes = toString cfg.quotaBackendBytes;
      initial-cluster-token = cfg.clusterToken;
    }
    // member.owned;
  # config-file makes etcd ignore its environment. Discovery and forced
  # recovery would replace the declared cluster.
  refused =
    lib.filter (key: builtins.match "[a-z][a-z0-9-]*" key == null || managed ? ${key} || lib.elem key ["config-file" "force-new-cluster" "discovery"] || lib.hasPrefix "discovery-" key) (lib.attrNames cfg.settings);
  environment = lib.mapAttrs' (key: lib.nameValuePair "ETCD_${lib.toUpper (lib.replaceStrings ["-"] ["_"] key)}") (
    {
      feature-gates = "InitialCorruptCheck=true";
      auto-compaction-mode = "periodic";
      watch-progress-notify-interval = "5s";
    }
    // lib.mapAttrs (_: render) cfg.settings
    // managed
  );
  # Unknown environment variables only warn. Parse the flags at build time.
  checks =
    lib.optional (cfg.settings != {} && pkgs.stdenv.buildPlatform.canExecute pkgs.stdenv.hostPlatform)
    (pkgs.runCommand "idr-etcd-settings" {} "${lib.escapeShellArgs (["${cfg.package}/bin/etcd"] ++ lib.mapAttrsToList (key: value: "--${key}=${render value}") cfg.settings ++ ["--version"])} > $out");
in {
  _class = "service";
  key = toString ./service-module.nix;
  imports = [
    (top.idr-lib.blockSecretRotation "etcd membership on ${unit} needs overlapping logins during a password change."
      (lib.optional (cfg.mode == "mesh" && cfg.initialMembers != null) cfg.membership.password))
    top.self.modules.service.preset
    top.self.modules.service.mesh
    top.self.modules.service.telemetry
    (lib.modules.importApply ./admission/service.nix top)
  ];

  options.idr.etcd =
    modes.host.options
    // modes.mesh.options
    // {
      mode = mkOption {
        type = types.enum ["host" "mesh"];
        description = ''
          Where the member runs. `host` gives it a network namespace of its
          own and works without the mesh, as for the etcd that the mesh itself
          uses. `mesh` runs it as a mesh workload with `idr.mesh.id`.
        '';
      };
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
        description = "Whether an uninitialized member bootstraps a new cluster or joins an existing one. Defaults to `new` for a host member. A mesh member needs it with `members`.";
      };
      clientPort = mkOption {
        type = types.port;
        default = 2379;
        description = ''
          Client port inside the member's network namespace. A host member
          serves plain HTTP on it when it has no HTTPS certificate or has
          clients on its private network. Nothing outside the namespace
          reaches that port unless granted.
        '';
      };
      localEndpoint = mkOption {
        type = types.raw;
        readOnly = true;
        default.local = {
          inherit (cfg) cluster;
          member = cfg.name;
        };
        defaultText = lib.literalMD "the host member's cluster and name";
        description = "What a proxy on the same machine takes as `idr.etcd.proxy.endpoints.<member>` to reach this host member without a client group.";
      };
    };

  config = lib.mkMerge [
    (lib.mkIf (cfg.mode == "host") modes.host.config)
    (lib.mkIf (cfg.mode == "mesh") modes.mesh.config)
    {
      assertions = [
        {
          assertion = refused == [];
          message = "etcd ${unit} has invalid or module-managed settings: ${lib.concatStringsSep ", " refused}.";
        }
        {
          assertion = misplaced == [];
          message = "etcd ${unit}: idr.etcd.mode = \"${cfg.mode}\" does not use ${lib.concatStringsSep ", " misplaced}.";
        }
      ];
      idr.secrets-used = secrets;
      idr.secrets-restarts = lib.unique (map (secret: secret.restartTarget) secrets);
      idr.stateDirectories.default = "/var/lib/private/${unit}";
      idr.telemetry = {
        metrics.etcd = lib.mkIf (collecting && metricsURL != "") {
          format = "prometheus";
          tcp.port = lib.toInt (lib.last (lib.splitString ":" metricsURL));
        };
        alerts.idr-etcd-member.rules = lib.mapAttrsRecursive (_: lib.mkDefault) (metrics.alerts unit);
      };
      process.argv = member.launcher ++ ["${cfg.package}/bin/etcd"];
      systemd.service = {
        # Null leaves an option out, or to the launcher to fill at runtime.
        environment = lib.filterAttrs (_: value: value != null) environment;
        restartTriggers = checks;
        serviceConfig = {
          SupplementaryGroups = lib.unique (member.groups ++ map (secret: secret.group) secrets);
          Type = member.serviceType or "notify";
          Restart = "on-failure";
          RestartSec = "5s";
          TimeoutStartSec = "300s";
          LimitNOFILE = lib.mkDefault 40000;
          StateDirectory = unit;
          StateDirectoryMode = "0700";
          IOSchedulingClass = "best-effort";
          IOSchedulingPriority = 2;
        };
      };
    }
  ];
}
