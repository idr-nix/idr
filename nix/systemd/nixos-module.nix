top: moduleArgs @ {
  config,
  pkgs,
  lib,
  ...
}: let
  services = config.idr.systemd.services;
  envSecret = name: config.idr.secrets."${name}-env";
in {
  key = toString ./nixos-module.nix;

  imports =
    [top.self.modules.nixos.secrets]
    ++ top.idr-lib.importApplyAll top [
      ./providers.nix
      ./modular-units.nix
      ./preset.nix
      ./data-directories.nix
      ./shared-mounts.nix
    ];

  options.idr.systemd.services = lib.mkOption {
    default = {};
    description = "Environment variables for systemd services, including values read from secrets.";
    type = lib.types.attrsOf (lib.types.submodule ({name, ...}: {
      options = {
        reloadOnEnvironmentChange = lib.mkOption {
          type = lib.types.bool;
          default = let
            service = moduleArgs.config.systemd.services.${name};
          in
            service.reload != "" || (service.serviceConfig ? ExecReload && toString service.serviceConfig.ExecReload != "");
          defaultText = "Whether the service defines a reload command.";
          description = "Whether to reload instead of restart the service when a secret value changes.";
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
            runtime with trailing newlines removed; booleans become "true" or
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
    }));
  };

  config = lib.mkIf (services != {}) {
    idr.secrets =
      lib.concatMapAttrs (name: service: {
        "${name}-env" = rec {
          secrets = lib.filterAttrs (_: top.idr-lib.isSecret) service.environment;
          exec = ''
            ${pkgs.jq}/bin/jq -rn \
              '$ARGS.positional[] as $name | $name + "=" + ($ENV[$name] | sub("\n+$"; "") | @sh)' \
              --args ${lib.escapeShellArgs (builtins.attrNames secrets)}
          '';
        };
      })
      services;

    # A service that does not reload restarts for a changed value.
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
        # Reloadable services must survive the generator restarting during activation.
        wants = lib.optional service.reloadOnEnvironmentChange "idr-secrets.service";
        requires = lib.optional (!service.reloadOnEnvironmentChange) "idr-secrets.service";
        after = ["idr-secrets.service" secret.reloadTarget secret.restartTarget];
        partOf = lib.optional service.reloadOnEnvironmentChange secret.reloadTarget;
        environment = lib.mapAttrs (_: value:
          if builtins.isBool value
          then lib.boolToString value
          else toString value)
        (lib.filterAttrs (_: value: !(top.idr-lib.isSecret value)) service.environment);
      })
      services;
  };
}
