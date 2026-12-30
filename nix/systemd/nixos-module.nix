top: {
  config,
  pkgs,
  lib,
  ...
}: let
  environmentOptions = {
    reloadOnEnvironmentChange = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Reload the service when an environment secret changes. Enable this
        only if the reload command applies the new values to the service.
        The running process keeps its original environment.
      '';
    };
    environment = lib.mkOption {
      type = lib.types.attrsOf (lib.types.oneOf [
        top.idr-lib.types.secret
        lib.types.str
        lib.types.number
        lib.types.bool
      ]);
      default = {};
      description = ''
        Environment variables of the service. Secret references are read at
        runtime with trailing newlines removed. Booleans become "true" or
        "false", and numbers become strings.
      '';
      example = lib.literalExpression ''
        {
          API_URL = "https://example.com";
          API_TOKEN = config.idr.secrets.api-token;
          WORKERS = 4;
          DEBUG = false;
        }
      '';
    };
  };
  services = config.idr.systemd.services;
  envSecret = name: config.idr.secrets."${name}-env";
  ready = "/run/idr-systemd-environments-ready";
  reloaded = lib.attrNames (lib.filterAttrs (name: service:
    !service.reloadOnEnvironmentChange
    && lib.any top.idr-lib.isSecret (lib.attrValues service.environment)
    && config.systemd.services.${name}.reloadIfChanged)
  services);
in {
  key = toString ./nixos-module.nix;

  imports =
    [
      top.self.modules.nixos.secrets
      (lib.modules.importApply ./modular-units.nix {inherit top environmentOptions;})
    ]
    ++ top.idr-lib.importApplyAll top [
      ./providers.nix
      ./preset.nix
      ./data-directories.nix
      ./shared-mounts.nix
    ];

  options.idr.systemd.services = lib.mkOption {
    default = {};
    description = "Environment variables for systemd services, including values read from secrets.";
    type = lib.types.attrsOf (lib.types.submodule {options = environmentOptions;});
  };

  config = lib.mkIf (services != {}) {
    assertions = [
      {
        assertion = reloaded == [];
        message = "idr.systemd.services: a deployment reloads a unit with reloadIfChanged where it would restart it, so a changed environment secret would not reach ${lib.concatStringsSep ", " reloaded}. Set reloadOnEnvironmentChange if the reload command applies the new values, or reloadIfChanged = false.";
      }
    ];

    idr.secrets =
      lib.concatMapAttrs (name: service: {
        "${name}-env" = rec {
          secrets = lib.filterAttrs (_: top.idr-lib.isSecret) service.environment;
          exec = import ../secrets/environment-file.nix {
            inherit pkgs lib;
            names = builtins.attrNames secrets;
            trim = true;
          };
        };
      })
      services;

    # A service that does not reload restarts for a changed value. One that
    # does is listed too, to be started if it failed before the first value.
    idr.secrets-restarts =
      lib.mapAttrsToList (name: service: {
        service = name;
        target = (envSecret name).restartTarget;
        enable = !service.reloadOnEnvironmentChange;
      })
      services;

    systemd.services =
      lib.mapAttrs (name: service: let
        secret = envSecret name;
      in {
        serviceConfig = {
          EnvironmentFile = [secret.path];
          SupplementaryGroups = [config.users.groups.keys.name secret.group];
        };
        unitConfig.ReloadPropagatedFrom = lib.optional service.reloadOnEnvironmentChange secret.reloadTarget;
        # Requires would restart the service with the generator on every switch.
        wants = ["idr-secrets.service"];
        after = ["idr-secrets.service" secret.reloadTarget secret.restartTarget];
        unitConfig.AssertPathExists = [ready];
        partOf = lib.optional service.reloadOnEnvironmentChange secret.reloadTarget;
        environment = lib.mapAttrs (_: value:
          if builtins.isBool value
          then lib.boolToString value
          else toString value)
        (lib.filterAttrs (_: value: !(top.idr-lib.isSecret value)) service.environment);
      })
      services
      // {
        # The generator preserves the last environment files even if it fails.
        idr-secrets.serviceConfig = {
          ExecStartPost = "${pkgs.coreutils}/bin/touch ${ready}";
          ExecStopPost = "${pkgs.coreutils}/bin/rm -f ${ready}";
        };
      };
  };
}
