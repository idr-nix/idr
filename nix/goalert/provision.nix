top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkIf mkOption types;
  inherit (config.idr) goalert mesh telemetry;
  inherit (goalert) provision;
  inherit (systemdPackage.stdenv.hostPlatform) system;
  pkgs = top.inputs.nixpkgs.legacyPackages.${system};
  program = lib.getExe top.self.packages.${system}.idr-goalert-provision;
  unit = config.systemd.unitName;
  active = provision != null;
  name = "goalert-provision";
  runtime = "${name}-${unit}";
  desired = "/run/${runtime}/resources.json";
  metrics = "/run/${runtime}/metrics.prom";
  sealed = "/run/${runtime}/loaded.json";
  declared = mesh.declarations.${name};
  resources =
    if active
    then {inherit (provision) services escalationPolicies;}
    else null;
  rendered = top.idr-lib.secretSettings {
    inherit name pkgs;
    settings = resources;
  };
  # Reference positions matter when multiple destinations share a secret.
  positions = lib.listToAttrs (lib.imap0 (i: secret: lib.nameValuePair (toString secret.path) i) rendered.secrets);
  targets = lib.unique ([provision.apiKey.reloadTarget] ++ rendered.restartTargets);
  controller = pkgs.writeText "goalert-provision.json" (builtins.toJSON {
    inherit (goalert) port;
    inherit (provision) interval;
    prefix = goalert.origin.path;
    key = provision.apiKey.path;
    declaration = desired;
    metrics =
      if telemetry.collecting
      then metrics
      else null;
    check = lib.optionals mesh.singleton.enable (lib.init declared.check ++ [sealed]);
  });
  idName = types.strMatching "[A-Za-z][-A-Za-z0-9_ ']{0,62}[-A-Za-z0-9_']";
  description = mkOption {
    type = types.nullOr types.str;
    default = null;
    description = "Description to apply. Null leaves an existing description alone.";
  };
  targetsOf = type: description:
    mkOption {
      type = types.listOf type;
      default = [];
      inherit description;
    };
  action = types.submodule {
    options = {
      type = mkOption {
        type = types.nonEmptyStr;
        description = "GoAlert destination type, for example builtin-webhook.";
      };
      args = mkOption {
        type = types.attrsOf (types.either types.str top.idr-lib.types.settingsSecret);
        default = {};
        description = "GoAlert destination arguments, with secret references for confidential values.";
      };
    };
  };
  step = types.submodule {
    options = {
      delayMinutes = mkOption {
        type = types.ints.between 1 9000;
        description = "Minutes to wait for acknowledgement before escalating.";
      };
      multiAck = mkOption {
        type = types.bool;
        default = false;
        description = "Continue notifications on this step after acknowledgement.";
      };
      userIDs = targetsOf (types.strMatching "[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}") "GoAlert user IDs. Users can edit the email addresses on their profiles.";
      schedules = targetsOf idName "Existing schedules by name.";
      rotations = targetsOf idName "Existing rotations by name.";
      actions = targetsOf action "Additional GoAlert destinations as GraphQL DestinationInput records.";
    };
  };
  validNames = entries: let
    names = lib.attrNames entries;
  in
    lib.all idName.check names && lib.allUnique (map lib.toLower names);
in {
  _class = "service";
  key = toString ./provision.nix;
  imports = [
    (top.idr-lib.blockSecretRotation "GoAlert issues provisioning API keys for a fixed GraphQL document. Issue and deploy a replacement before revoking the old key."
      (lib.optional active provision.apiKey))
  ];
  options.idr.goalert = {
    provisionQuery = mkOption {
      type = types.str;
      default = builtins.readFile ./provision/operations.graphql;
      defaultText = lib.literalMD "The GraphQL document shipped with the provisioner.";
      readOnly = true;
      description = "Query to supply when creating the provisioning API key in GoAlert.";
    };
    provision = mkOption {
      type = types.nullOr (types.submodule {
        options = {
          apiKey = mkOption {
            type = top.idr-lib.types.secret;
            description = "GoAlert GraphQL API key with the user role and provisionQuery document.";
          };
          interval = mkOption {
            type = types.ints.positive;
            default = 300;
            description = "Seconds between successful checks for changes.";
          };
          services = mkOption {
            type = types.attrsOf (types.submodule {
              options = {
                inherit description;
                escalationPolicy = mkOption {
                  type = idName;
                  description = "Name of an existing or declared escalation policy.";
                };
              };
            });
            default = {};
            description = "Services to create or reconcile by name. Omission preserves services, keys and alerts.";
          };
          escalationPolicies = mkOption {
            type = types.attrsOf (types.submodule {
              options = {
                inherit description;
                repeat = mkOption {
                  type = types.nullOr (types.ints.between 0 5);
                  default = null;
                  description = "Repetitions after the final step. Null leaves the current value or GoAlert's default.";
                };
                steps = mkOption {
                  type = types.nullOr (types.listOf step);
                  default = null;
                  description = "Ordered list of all steps in this policy. Null leaves existing steps untouched.";
                };
              };
            });
            default = {};
            description = "Policies to create or reconcile by name. Omitted policies and on-call overrides are preserved.";
          };
        };
      });
      default = null;
      description = "Optional management of GoAlert services and escalation policies through its GraphQL API.";
    };
  };
  config = lib.mkMerge [
    # Publish withdrawals too so an old candidate cannot restore a removed declaration.
    (mkIf mesh.singleton.enable {
      idr.mesh.declarations.${name} = {
        file = pkgs.writeText "goalert-resources.json" (builtins.toJSON (top.idr-lib.mapSettingsSecrets (secret: positions.${toString secret.path}) resources));
        inherit (rendered) secrets;
      };
    })
    (mkIf active {
      assertions = [
        {
          assertion = validNames provision.services && validNames provision.escalationPolicies;
          message = "Use GoAlert service and policy names on ${unit} (2 to 64 characters starting with a letter, unique regardless of case).";
        }
      ];
      idr.secrets-used = [provision.apiKey] ++ rendered.secrets;
      idr.secrets-restarts-units.provision = rendered.restartTargets;
      idr.mesh.units = lib.optional mesh.enable "provision";
      idr.network.units = lib.optional (!mesh.enable) "provision";
      systemd.services.provision = {
        description = "Reconcile GoAlert services and escalation policies on ${unit}";
        wantedBy = lib.optional (!mesh.enable) "${unit}.service";
        wants = targets;
        after = ["${unit}.service"] ++ targets;
        partOf = ["${unit}.service"];
        serviceConfig = {
          DynamicUser = true;
          RuntimeDirectory = runtime;
          SupplementaryGroups = [provision.apiKey.group];
          UMask = "0077";
          LoadCredential = rendered.credentials;
          ExecStartPre =
            [(rendered.render desired)]
            ++ lib.optional mesh.singleton.enable (
              lib.concatStringsSep " " ([
                  (lib.head declared.check)
                  "seal"
                  sealed
                  (toString declared.file)
                ]
                ++ map (entry: "%d/${lib.head (lib.splitString ":" entry)}") rendered.credentials)
            );
          ExecStart = "${program} ${controller}";
          Restart = "on-failure";
          RestartSec = 5;
        };
      };
      idr.telemetry.metrics.goalert-provision = mkIf telemetry.collecting {
        format = "prometheus";
        file = metrics;
      };
    })
  ];
}
