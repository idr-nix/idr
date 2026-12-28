top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkIf mkOption types;
  inherit (config.idr) listmonk mesh telemetry;
  inherit (listmonk) provision;
  inherit (systemdPackage.stdenv.hostPlatform) system;
  pkgs = top.inputs.nixpkgs.legacyPackages.${system};
  program = lib.getExe top.self.packages.${system}.idr-listmonk-provision;
  active = provision != null;
  unit = config.systemd.unitName;
  name = "listmonk-provision";
  runtime = "${name}-${unit}";
  metrics = "/run/${runtime}/metrics.prom";

  optional = type: description:
    mkOption {
      inherit description;
      type = types.nullOr type;
      default = null;
    };
  existing = optional types.ints.positive "Manage this existing numeric ID, for example when renaming. Null selects a unique name or creates it.";

  lists = types.attrsOf (types.submodule {
    options = {
      id = existing;
      type = optional (types.enum ["public" "private" "temporary"]) "List visibility. Null creates a private list and preserves existing visibility.";
      optin = optional (types.enum ["single" "double"]) "Subscription policy at creation. Null creates a double opt-in list. An explicit policy must match an existing list.";
      status = optional (types.enum ["active" "archived"]) "List status. Null preserves the existing status or creates an active list.";
      tags = optional (types.listOf types.nonEmptyStr) "List tags. Null preserves existing tags and an empty list clears them.";
      description = optional types.nonEmptyStr "List description. Null leaves it unchanged.";
    };
  });
  templates = types.attrsOf (types.submodule {
    options = {
      id = existing;
      type = mkOption {
        type = types.enum ["campaign" "campaign_visual" "tx"];
        default = "campaign";
        description = "Template type, fixed at creation.";
      };
      subject = optional types.nonEmptyStr "Subject for a transactional (tx) template.";
      body = mkOption {
        type = types.nonEmptyStr;
        description = "Template body, including the content placeholder for a campaign template.";
      };
      body_source = optional types.nonEmptyStr "Source for the visual editor. Null preserves the existing source.";
    };
  });
  desired = pkgs.writeText "listmonk-resources.json" (builtins.toJSON (
    if active
    then {inherit (provision) lists templates;}
    else null
  ));
  declaration =
    if !active
    then desired
    else
      pkgs.runCommand "listmonk-declaration.json" {} ''
        ${lib.optionalString (pkgs.stdenv.buildPlatform.canExecute pkgs.stdenv.hostPlatform) "${program} --check ${desired}"}
        cp ${desired} "$out"
      '';
  controller = pkgs.writeText "listmonk-provision.json" (builtins.toJSON {
    inherit declaration;
    inherit (provision) username interval;
    token = provision.token.path;
    url = listmonk.localURL;
    metrics =
      if telemetry.collecting
      then metrics
      else null;
    check = lib.optionals mesh.singleton.enable mesh.declarations.${name}.check;
  });
in {
  _class = "service";
  key = toString ./provision.nix;
  imports = [
    (top.idr-lib.blockSecretRotation "listmonk issues API tokens. Deploy a second API user and token before retiring the first."
      (lib.optional active provision.token))
  ];
  options.idr.listmonk.provision = mkOption {
    type = types.nullOr (types.submodule {
      options = {
        username = mkOption {
          type = types.nonEmptyStr;
          description = "The listmonk API user's login.";
        };
        token = mkOption {
          type = top.idr-lib.types.secret;
          description = "Token issued to the listmonk API user.";
        };
        interval = mkOption {
          type = types.ints.positive;
          default = 300;
          description = "Seconds between successful reconciliations.";
        };
        lists = mkOption {
          type = lists;
          default = {};
          description = "Lists by name. Omission preserves each list and its subscriptions.";
        };
        templates = mkOption {
          type = templates;
          default = {};
          description = "Templates by name. Omission preserves each template and the default selection.";
        };
      };
    });
    default = null;
    description = "Optional lists and templates to reconcile through the local listmonk API.";
  };

  config = lib.mkMerge [
    # Withdrawing a declaration also stops an older candidate from applying it.
    (mkIf mesh.singleton.enable {
      idr.mesh.declarations.${name}.file = declaration;
    })
    (mkIf active {
      assertions = [
        {
          assertion = lib.all (tpl: (tpl.type == "tx") == (tpl.subject != null)) (lib.attrValues provision.templates);
          message = "Set a subject for each transactional listmonk template on ${unit} and omit it for campaign templates.";
        }
      ];
      idr.secrets-used = [provision.token];
      idr.mesh.units = lib.optional mesh.enable "provision";
      idr.network.units = lib.optional (!mesh.enable) "provision";
      systemd.services.provision = {
        description = "Reconcile listmonk lists and templates for ${unit}";
        wantedBy = lib.optional (!mesh.enable) "${unit}.service";
        wants = [provision.token.reloadTarget];
        after = ["${unit}.service" provision.token.reloadTarget];
        partOf = ["${unit}.service"];
        serviceConfig = {
          DynamicUser = true;
          RuntimeDirectory = runtime;
          SupplementaryGroups = [provision.token.group];
          ExecStart = "${program} ${controller}";
          Restart = "on-failure";
          RestartSec = 5;
        };
      };
      idr.telemetry.metrics.listmonk-provision = mkIf telemetry.collecting {
        format = "prometheus";
        file = metrics;
      };
    })
  ];
}
