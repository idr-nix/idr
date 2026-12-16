top: name: {
  config,
  lib,
  options,
  systemdPackage,
  ...
}: let
  inherit (lib) mkOption types;
  inherit (top) idr-lib;
  k = idr-lib.kubernetes;
  cfg = config.idr.${name};
  pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
  versions = import ./version.nix lib;
  program = lib.getExe top.self.packages.${systemdPackage.stdenv.hostPlatform.system}.idr-kubernetes-control-plane;
  binary = "${cfg.package}/bin/${name}";
  apiServer = name == "kube-apiserver";
  manager = name == "kube-controller-manager";
  address = types.addCheck types.str (ip: idr-lib.isIPv4 ip || idr-lib.isIPv6 ip);
  flagType = types.oneOf [types.str types.bool types.int types.path idr-lib.types.settingsSecret];
  flagValue = v:
    if idr-lib.isSecret v
    then toString v.path
    else if builtins.isPath v || lib.isDerivation v
    then "${v}"
    else lib.generators.mkValueStringDefault {} v;
  listener =
    {
      bind-address = cfg.bindAddress;
      secure-port = cfg.port;
    }
    // lib.optionalAttrs (cfg.serving != null) {
      tls-cert-file = cfg.serving.cert;
      tls-private-key-file = cfg.serving.certKey;
    };
  component =
    if apiServer
    then
      import ./apiserver.nix {
        inherit cfg lib idr-lib k address pkgs versions systemdPackage;
        unit = config.systemd.unitName;
        guard = program + " version";
      }
    else
      import ./client.nix {
        inherit cfg lib idr-lib k pkgs manager argumentsFor name systemdPackage versions;
        unit = config.systemd.unitName;
        network = options ? idr.network;
      };
  managed = listener // component.flags;
  invalid = lib.filter (key:
    builtins.match "[a-z][a-z0-9-]*" key
    == null
    || (managed ? ${key} && key != "enable-admission-plugins")
    || lib.elem key ["tls-cert-file" "tls-private-key-file" "version" "help"]
    || component.reserved key) (lib.attrNames cfg.flags);
  flags = component.defaults // cfg.flags // managed;
  argumentsFor = attrs:
    lib.concatLists (lib.mapAttrsToList (key: value:
      map (v: "--${key}=${flagValue v}") (lib.toList value))
    attrs);
  arguments = argumentsFor flags;
  # --version parses native flag values without loading credentials or
  # attempting a connection. Check only when the target can run here.
  check = pkgs.runCommand "check-${name}-flags" {} ''
    ${binary} ${lib.escapeShellArgs arguments} --version > "$out"
    ${component.check or ""}
  '';
  flagSecrets = flags: lib.filter idr-lib.isSecret (lib.concatMap lib.toList (lib.attrValues flags));
  restart = flagSecrets (removeAttrs cfg.flags (component.followed or [])) ++ component.restart;
  allSecrets = flagSecrets cfg.flags ++ component.restart ++ component.live ++ k.leafSecrets cfg.serving;
in {
  _class = "service";
  key = "${toString ./service.nix}:${name}";
  imports = with top.self.modules.service;
    [preset telemetry]
    ++ lib.optionals apiServer [
      (k.needs cfg.etcd.servers [])
      (import ./authorities.nix top)
    ];

  options.idr.${name} =
    {
      package = lib.mkPackageOption pkgs "kubernetes" {};
      bindAddress = mkOption {
        type = address;
        default = "127.0.0.1";
        description = "Local IP for the HTTPS listener in this service's network namespace.";
      };
      port = mkOption {
        type =
          types.ints.between (
            if apiServer
            then 1
            else 0
          )
          65535;
        default =
          if apiServer
          then 6443
          else if manager
          then 10257
          else 10259;
        description = "HTTPS port for ${name}." + lib.optionalString (!apiServer) " Zero disables diagnostics.";
      };
      serving = mkOption ({
          type =
            if apiServer
            then k.types.leaf
            else types.nullOr k.types.leaf;
          description = "Serving certificate and key." + lib.optionalString (!apiServer) " Null uses the upstream ephemeral certificate for local diagnostics.";
        }
        // lib.optionalAttrs (!apiServer) {default = null;});
      flags = mkOption {
        type = types.attrsOf (types.either flagType (types.nonEmptyListOf flagType));
        default = {};
        description = "Additional ${name} flags without leading dashes. Lists repeat the flag. Use a secret to supply a file path.";
      };
    }
    // component.options;

  config = lib.mkMerge [
    (component.config or {})
    (lib.optionalAttrs (apiServer && options ? idr.network) {idr.network.units = ["version"];})
    {
      assertions =
        component.assertions
        ++ [
          {
            assertion = versions.valid cfg;
            message = "Set ${name}'s emulated-version to a major.minor version no later than its package.";
          }
          {
            assertion = invalid == [];
            message = "${name} has invalid or module-managed flags: ${lib.concatStringsSep ", " invalid}.";
          }
        ];
      idr.secrets-used = allSecrets;
      idr.secrets-restarts = lib.unique (map (s: s.restartTarget) restart);
      idr.telemetry.alerts.idr-kubernetes-control-plane-failures = {
        language = "logql";
        rules.IdrKubernetesControlPlaneFailing = lib.mapAttrsRecursive (_: lib.mkDefault) {
          expr = ''sum by (machine, source) (count_over_time({source="${config.systemd.unitName}"} |= "${config.systemd.unitName}.service: Failed with result" [15m])) > 5'';
          annotations.summary = "${name} ({{ $labels.source }}) on {{ $labels.machine }} failed {{ $value }} times within 15 minutes. Its journal has the reason.";
        };
      };
      process.argv = lib.optionals (versions.oldest cfg != versions.effective cfg) [program "version" "exec" component.selected] ++ [binary] ++ arguments;
      systemd.service = {
        restartTriggers = lib.optional (pkgs.stdenv.buildPlatform.canExecute pkgs.stdenv.hostPlatform) check;
        serviceConfig =
          {
            Type =
              if apiServer
              then "notify"
              else "exec";
            SupplementaryGroups = lib.unique (map (s: s.group) allSecrets);
            Restart = "on-failure";
            RestartSec = "5s";
          }
          // lib.optionalAttrs (cfg.port > 0 && cfg.port < 1024) {
            AmbientCapabilities = ["CAP_NET_BIND_SERVICE"];
          }
          // lib.optionalAttrs apiServer {
            # API identity Leases are keyed by hostname, even for replicas
            # sharing a machine. Each advertised backend has its own address.
            ProtectHostname = "yes:api-${builtins.substring 0 24 (builtins.hashString "sha256" cfg.advertiseAddress)}";
          };
      };
    }
  ];
}
