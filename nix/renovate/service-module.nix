top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkOption types mkDefault;
  inherit (top.idr-lib) isSecret;
  inherit (config.idr) mesh;
  pkgs = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system};
  unit = config.systemd.unitName;
  # The mesh monitors the main unit between scans. Leave it to the mesh's
  # network provider and run Renovate in an elected helper.
  scan =
    if mesh.enable
    then "scan"
    else "";
  scanUnit = top.idr-lib.serviceUnitName unit scan;
  instance = "renovate-${top.idr-lib.shortHash 16 unit}";
  runtime = "/run/${instance}";
  cfg = config.idr.renovate;
  inherit (cfg) settings;
  inherit
    (top.idr-lib.types.jsonMergedBy {
      key = _: null;
      atomTypes = [top.idr-lib.types.settingsSecret];
    })
    json
    ;
  # Renovate accepts these private keys either as strings or as file names.
  files = lib.filterAttrs (_: isSecret) (builtins.intersectAttrs {
      privateKeyPath = null;
      privateKeyPathOld = null;
    }
    settings);
  rendered = top.idr-lib.secretSettings {
    inherit pkgs;
    name = instance;
    settings = settings // lib.mapAttrs (key: _: "/run/credentials/${scanUnit}.service/${key}") files;
  };
  secrets = rendered.secrets ++ lib.attrValues files;
  targets = lib.unique (map (s: s.restartTarget) secrets);
  protected = value:
    isSecret value
    || (lib.isString value && builtins.match "[{][{][[:space:]]*secrets[.][a-zA-Z0-9_]+[[:space:]]*[}][}]" value != null);
  checkedCredentials = object:
    lib.all (key: (object.${key} or null) == null || protected object.${key})
    ["token" "password" "forkToken" "npmToken" "privateKey" "privateKeyOld" "gitPrivateKey" "gitPrivateKeyPassphrase" "httpsPrivateKey"];
  validSecrets = object:
    checkedCredentials object
    && lib.all checkedCredentials (object.hostRules or [])
    && lib.all isSecret (lib.attrValues (object.secrets or {}));
  repositories = settings.repositories or [];
  validate = pkgs.runCommand "${instance}-config-checked" {} ''
    export HOME="$TMPDIR"
    ${lib.getExe' systemdPackage "systemd-analyze"} calendar -- ${lib.escapeShellArg cfg.schedule} > /dev/null
    ${lib.getExe' cfg.package "renovate-config-validator"} ${rendered.placeholders}
    touch "$out"
  '';
  grant = config.idr.envoy.gateways.${cfg.egress}.egress.forwardProxy or null;
  proxy =
    if cfg.egress == null
    then null
    else grant.url or null;
  direct = lib.concatStringsSep "," (lib.unique (
    ["localhost" "127.0.0.1" "::1" "[::1]" ".mesh"]
    ++ map (lib.removePrefix "*") (lib.concatMap (peer: peer.names) (lib.attrValues mesh.peers))
  ));
in {
  _class = "service";
  key = toString ./service-module.nix;
  imports = [
    top.self.modules.service.preset
    top.self.modules.service.telemetry
    top.self.modules.service.envoy-gateways
    (lib.modules.importApply ./telemetry.nix {inherit instance pkgs unit scan scanUnit;})
  ];

  options.idr.renovate = {
    package = lib.mkPackageOption pkgs "renovate" {};
    packages = mkOption {
      type = types.listOf types.package;
      default = [];
      description = "Tools on Renovate's PATH in addition to Git, such as package managers needed for lock files.";
    };
    schedule = mkOption {
      type = types.nonEmptyStr;
      default = "daily";
      description = "Systemd calendar expression for starting Renovate. Its own schedule settings control when updates are eligible.";
    };
    egress = mkOption {
      type = types.nullOr types.nonEmptyStr;
      default = null;
      description = "Envoy gateway whose forward proxy grant handles HTTP and HTTPS outside the mesh.";
    };
    settings = mkOption {
      type = types.lazyAttrsOf json;
      default = {};
      description = ''
        Native Renovate global configuration. Supply tokens, passwords and
        private keys as runtime secrets, including inside hostRules. Use
        repositories to select projects or enable autodiscover explicitly.
      '';
    };
  };

  config = {
    assertions = [
      {
        assertion = !mesh.singleton.enable || mesh.enable;
        message = "Enable the mesh for a single active Renovate ${unit}.";
      }
      {
        assertion = !lib.elem config.idr.network.namespace ["root" "physical"];
        message = "Give Renovate ${unit} a mesh ID or a private network namespace.";
      }
      {
        assertion = cfg.egress == null || (mesh.enable && proxy != null && grant.passwords == []);
        message = "Set the mesh ID of Renovate ${unit} and give it a dedicated forward proxy grant without passwords.";
      }
      {
        assertion = settings.platform != "forgejo" || (protected (settings.token or null) && lib.isString (settings.endpoint or null) && builtins.match "https?://[^/@?#[:space:]]+(/[^?#[:space:]]*)?" settings.endpoint != null);
        message = "Give Renovate ${unit} a Forgejo endpoint and a runtime secret as settings.token.";
      }
      {
        assertion = lib.isList repositories && (repositories != [] || (settings.autodiscover or false) || settings.platform == "local");
        message = "Select settings.repositories for Renovate ${unit} or enable settings.autodiscover.";
      }
      {
        assertion = validSecrets settings && lib.all validSecrets (lib.filter lib.isAttrs repositories);
        message = "In Renovate ${unit}, use runtime secrets for tokens, private keys and passwords, including in hostRules.";
      }
    ];

    idr.renovate.settings = {
      platform = mkDefault "forgejo";
      binarySource = mkDefault "global";
      cacheDir = mkDefault "/var/cache/${instance}";
      deleteConfigFile = mkDefault true;
      exitCodeForErrors = mkDefault true;
      internalHostAccess = mkDefault "block";
      useCloudMetadataServices = mkDefault false;
      # A repository's own settings can override a top-level automerge default.
      force.automerge = mkDefault false;
    };
    idr.secrets-used = secrets;
    idr.mesh.singleton.enable = mkDefault mesh.enable;
    idr.mesh.units = lib.optional mesh.enable scan;

    process.argv = lib.optional (!mesh.enable) (lib.getExe cfg.package);
    systemd.services.${scan} = {
      description = "Propose dependency updates with Renovate for ${unit}";
      wantedBy = lib.mkOverride 900 [];
      # Each scan gets current credentials and settings. A switch must not
      # interrupt a push or run another scan to apply a changed credential.
      restartIfChanged = false;
      # A target normally waits for all the services it wants. Ownership
      # should be visible as soon as the network is ready, even on a long scan.
      after = targets ++ lib.optional mesh.singleton.enable "idr-mesh-active@${unit}.target";
      wants = targets;
      path = [pkgs.git] ++ cfg.packages;
      environment =
        {
          HOME = runtime;
          RENOVATE_CONFIG_FILE = "${runtime}/config.json";
          GIT_TERMINAL_PROMPT = "0";
        }
        // lib.optionalAttrs (proxy != null) {
          HTTP_PROXY = proxy;
          HTTPS_PROXY = proxy;
          http_proxy = proxy;
          https_proxy = proxy;
          NO_PROXY = mkDefault direct;
          no_proxy = mkDefault direct;
        };
      restartTriggers = lib.optional (pkgs.stdenv.buildPlatform.canExecute pkgs.stdenv.hostPlatform) validate;
      serviceConfig = {
        Type = "oneshot";
        ExecStart = lib.mkIf mesh.enable (lib.getExe cfg.package);
        DynamicUser = true;
        RuntimeDirectory = instance;
        RuntimeDirectoryMode = "0700";
        CacheDirectory = instance;
        CacheDirectoryMode = "0700";
        WorkingDirectory = runtime;
        LoadCredential = rendered.credentials ++ lib.mapAttrsToList (key: secret: "${key}:${toString secret.path}") files;
        ExecStartPre = rendered.render "${runtime}/config.json";
        TimeoutStartSec = mkDefault "2h";
        # Node's V8 compiler needs executable mappings.
        MemoryDenyWriteExecute = lib.mkOverride 999 false;
      };
    };
    systemd.timers."" = {
      wantedBy =
        if mesh.enable
        then ["${unit}.service"]
        else ["timers.target"];
      partOf = lib.optional mesh.enable "${unit}.service";
      timerConfig = {
        Unit = "${scanUnit}.service";
        OnCalendar = cfg.schedule;
        RandomizedDelaySec = mkDefault "5m";
        Persistent = true;
      };
    };
  };
}
