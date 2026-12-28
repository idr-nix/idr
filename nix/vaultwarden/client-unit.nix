# The unit of a reconciler, which organizations.nix and publications.nix fill.
top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkOption types;
  inherit (systemdPackage.stdenv.hostPlatform) system;
  pkgs = top.inputs.nixpkgs.legacyPackages.${system};
  inherit (config.idr) mesh telemetry;
  cfg = config.idr.vaultwarden;
  inherit (cfg) account server;
  inherit (cfg.reconciler) command targets;
  unit = config.systemd.unitName;
  name = "vaultwarden-${command}";
  runtime = "${name}-${unit}";
  directory = "/run/${runtime}";
  sealed = "${directory}/loaded.json";
  controller =
    if mesh.enable
    then mesh.id
    else unit;
  secrets =
    {
      client-secret = account.clientSecret;
      master-password = account.masterPassword;
    }
    // cfg.reconciler.secrets;
  # The same device on every replica and at every sign-in.
  device = let
    hash = builtins.hashString "sha256" "idr-${name}/${account.id}/${controller}";
    part = builtins.substring;
  in "${part 0 8 hash}-${part 8 4 hash}-5${part 12 3 hash}-8${part 15 3 hash}-${part 18 12 hash}";
  builder =
    if pkgs.stdenv.buildPlatform.canExecute pkgs.stdenv.hostPlatform
    then cfg.cli
    else pkgs.buildPackages.bitwarden-cli;
  # Choosing the server at runtime would first ask Bitwarden's own one.
  seed =
    pkgs.runCommand "vaultwarden-cli.json" {
      nativeBuildInputs = [builder pkgs.buildPackages.jq];
      inherit (server) url;
      inherit device;
    } ''
      export HOME="$PWD" BITWARDENCLI_APPDATA_DIR="$PWD" BW_NOINTERACTION=true
      bw config server "$url" > /dev/null
      jq -e --arg url "$url" '.global_environment_environment.urls.base == $url' data.json > /dev/null
      jq --arg device "$device" '.global_applicationId_appId = $device' data.json > "$out"
    '';
  # Without store paths, so that replicas on different versions agree.
  declaration = pkgs.writeText "${name}.json" (builtins.toJSON {
    version = 1;
    inherit (server) url;
    account = account.id;
    targets = map (target: removeAttrs target ["verify"]) targets;
  });
  declared = mesh.declarations.${name};
  settings = pkgs.writeText "${runtime}.json" (builtins.toJSON {
    inherit controller device seed targets;
    inherit (server) url;
    inherit (cfg) interval;
    account = account.id;
    program = lib.getExe cfg.cli;
    directory = "${directory}/cli";
    metrics =
      if telemetry.collecting
      then "${directory}/metrics.prom"
      else null;
    mesh =
      if mesh.enable
      then {
        lease = "/run/idr-mesh/leases/${name}.json";
        check = lib.init declared.check ++ [sealed];
      }
      else null;
  });
  metric = suffix: ''idr_vaultwarden_${command}_${suffix}{controller=${builtins.toJSON controller},endpoint="files"}'';
in {
  _class = "service";
  key = toString ./client-unit.nix;
  imports = [
    top.self.modules.service.preset
    (lib.modules.importApply ../mesh/service-module.nix top)
    top.self.modules.service.telemetry
    (lib.modules.importApply ./client-options.nix top)
    (top.idr-lib.blockSecretRotation "Vaultwarden keeps one API key and one master password for the account of ${unit}. Change them in the web vault first." [account.clientSecret account.masterPassword])
  ];

  options.idr.vaultwarden.reconciler = mkOption {
    internal = true;
    description = "What the unit reconciles.";
    type = types.submodule {
      options = {
        command = mkOption {
          type = types.enum ["organizations" "publications"];
          description = "Command of idr-vaultwarden.";
        };
        targets = mkOption {
          type = types.listOf types.attrs;
          description = "Its targets, naming credentials in place of secrets.";
        };
        secrets = mkOption {
          type = types.attrsOf types.raw;
          description = "Secrets by the names of their credentials.";
        };
      };
    };
  };

  config = {
    assertions = [
      {
        assertion = !lib.elem config.idr.network.namespace ["root" "physical"];
        message = "Give ${unit} a private network namespace with idr.mesh.id or idr.network.join.";
      }
      {
        assertion = lib.allUnique (map (target: target.name) targets) && lib.all (target: builtins.match "[a-zA-Z0-9_.-]+" target.name != null) targets && targets != [];
        message = "Declare idr.vaultwarden.${command} on ${unit}, with names of letters, digits, dots, dashes and underscores.";
      }
    ];

    idr.mesh.declarations = lib.mkIf mesh.enable {
      ${name} = {
        file = declaration;
        secrets = lib.attrValues secrets;
        lease = name;
      };
    };
    idr.secrets-used = lib.attrValues secrets;
    idr.secrets-restarts = lib.unique (map (secret: secret.restartTarget) (lib.attrValues secrets));

    process.argv = [(lib.getExe top.self.packages.${system}.idr-vaultwarden) command "${settings}"];
    systemd.service = {
      description = "Reconcile Vaultwarden ${command} for ${unit}";
      environment = {
        NODE_EXTRA_CA_CERTS = toString server.caBundle;
        SYSTEM_CERTIFICATE_PATH = toString server.caBundle;
      };
      serviceConfig = {
        Type = "exec";
        DynamicUser = true;
        RuntimeDirectory = runtime;
        RuntimeDirectoryMode = "0700";
        UMask = "0077";
        LoadCredential = lib.mapAttrsToList (key: secret: "${key}:${secret.path}") secrets;
        ExecStartPre = lib.optional mesh.enable (lib.concatStringsSep " " ([
            (lib.head declared.check)
            "seal"
            sealed
            "${declaration}"
          ]
          ++ map (key: "%d/${key}") (lib.attrNames secrets)));
        # The JavaScript engine of the Bitwarden CLI compiles at runtime.
        MemoryDenyWriteExecute = false;
        RestrictAddressFamilies = ["AF_INET" "AF_INET6" "AF_NETLINK" "AF_UNIX"];
        Restart = "always";
        RestartSec = 5;
      };
    };

    idr.telemetry = lib.mkIf telemetry.collecting {
      metrics.${name} = {
        format = "prometheus";
        file = "${directory}/metrics.prom";
      };
      alerts."idr-${name}".rules = lib.mapAttrsRecursive (_: lib.mkDefault) {
        IdrVaultwardenReconcilerStalled = {
          expr = "sum(increase(${metric "passes_total"}[${toString (3 * cfg.interval + 300)}s])) == 0 or absent(${metric "passes_total"})";
          for = "5m";
          annotations.summary = "No instance of the Vaultwarden reconciler ${unit} is checking its ${command}.";
        };
        IdrVaultwardenReconcilerSlow = {
          expr = "${metric "duration_seconds"} > 120 or rate(${metric "cpu_seconds_total"}[15m]) > 0.2";
          annotations.summary = "The Vaultwarden reconciler {{ $labels.source }} on {{ $labels.machine }} takes over two minutes or a fifth of a CPU.";
        };
      };
    };
  };
}
