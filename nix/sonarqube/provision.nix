{
  top,
  bootstrap,
  url,
  next,
}: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkOption mkIf types;
  inherit (config.idr) mesh telemetry sonarqube;
  inherit (sonarqube) provision;
  active = provision != null;
  unit = config.systemd.unitName;
  inherit (systemdPackage.stdenv.hostPlatform) system;
  pkgs = top.inputs.nixpkgs.legacyPackages.${system};
  program = lib.getExe top.self.packages.${system}.idr-sonarqube-provision;
  token = provision.token != null;
  login = next != null && !token;
  credentials =
    {
      auth =
        if token
        then provision.token
        else sonarqube.adminPassword;
    }
    // lib.optionalAttrs login {inherit next;};
  targets = map (secret: secret.restartTarget) (lib.attrValues credentials);
  name = "sonarqube-provision";
  runtime = "${name}-${unit}";
  metrics = "/run/${runtime}/metrics.prom";
  own = ''source=${builtins.toJSON unit},endpoint="files"'';
  permissions = description:
    mkOption {
      inherit description;
      default = {};
      type = types.attrsOf (types.listOf (types.enum [
        "user"
        "codeviewer"
        "scan"
        "issueadmin"
        "securityhotspotadmin"
        "admin"
      ]));
    };
  project = types.submodule ({name, ...}: {
    options = {
      name = mkOption {
        type = types.nonEmptyStr;
        default = name;
        defaultText = lib.literalMD "The project key.";
        description = "Initial display name. A scanner may change it.";
      };
      mainBranch = mkOption {
        type = types.nullOr types.nonEmptyStr;
        default = null;
        description = "Main branch at creation. Null uses the instance default.";
      };
      visibility = mkOption {
        type = types.nullOr (types.enum ["public" "private"]);
        default = null;
        description = "Project visibility. Null creates a private project and leaves existing visibility unchanged.";
      };
      qualityGate = mkOption {
        type = types.nullOr types.nonEmptyStr;
        default = null;
        description = "Name of the required quality gate. Null leaves the project's selection unchanged.";
      };
      permissions = mkOption {
        default = null;
        description = "Direct grants to manage. Null leaves project permissions untouched, including in strict mode.";
        type = types.nullOr (types.submodule {
          options = {
            users = permissions "Direct permissions per login. An empty list revokes the user's direct grants.";
            groups = permissions "Project permissions per group. An empty list revokes the group's grants.";
          };
        });
      };
    };
  });
  condition = types.submodule {
    options = {
      metric = mkOption {
        type = types.nonEmptyStr;
        description = "SonarQube metric key.";
      };
      op = mkOption {
        type = types.enum ["GT" "LT"];
        description = "Operator for a failing comparison.";
      };
      error = mkOption {
        type = types.nonEmptyStr;
        description = "Failure threshold as accepted by the Web API.";
      };
    };
  };
  validGroups = groups: lib.all (group: group != "" && lib.toLower group != "anyone") (lib.attrNames groups);
  valid = key: project: let
    grants = project.permissions;
    assignments = lib.attrValues grants.users ++ lib.attrValues grants.groups;
  in
    builtins.match "[a-zA-Z0-9:_.-]+" key
    != null
    && builtins.match "[0-9]+" key == null
    && builtins.stringLength key <= 400
    && (grants
      == null
      || (
        !lib.elem "" (lib.attrNames grants.users)
        && validGroups grants.groups
        && (project.visibility != "public" || !lib.any (p: lib.elem "user" p || lib.elem "codeviewer" p) assignments)
      ));
  desired = pkgs.writeText "sonarqube-resources.json" (builtins.toJSON (
    if active
    then {inherit (provision) projects groups qualityGates strict;}
    else null
  ));
  declaration =
    if !active
    then desired
    else
      pkgs.runCommand "sonarqube-declaration.json" {} ''
        ${lib.optionalString (pkgs.stdenv.buildPlatform.canExecute pkgs.stdenv.hostPlatform) "${program} --check ${desired}"}
        cp ${desired} "$out"
      '';
  controller = pkgs.writeText "sonarqube-provision.json" (builtins.toJSON {
    inherit declaration token;
    inherit (sonarqube) port;
    inherit (provision) interval;
    context = sonarqube.settings."sonar.web.context" or "";
    metrics =
      if telemetry.collecting
      then metrics
      else null;
    check = lib.optionals mesh.singleton.enable mesh.declarations.${name}.check;
  });
in {
  _class = "service";
  key = toString ./provision.nix;
  options.idr.sonarqube.provision = mkOption {
    default = null;
    description = "Optional resources to reconcile through SonarQube's local Web API.";
    type = types.nullOr (types.submodule {
      options = {
        token = mkOption {
          type = types.nullOr top.idr-lib.types.secret;
          default = null;
          description = "Administrator user token. Null uses the server's local administrator password.";
        };
        projects = mkOption {
          type = types.attrsOf project;
          default = {};
          description = "Projects by key. Omitted projects and their analysis history are preserved.";
        };
        groups = mkOption {
          default = {};
          type = types.attrsOf (types.submodule {
            options.description = mkOption {
              type = types.nullOr types.str;
              default = null;
              description = "Group description. Null leaves it unchanged.";
            };
          });
          description = "Groups by name. This leaves membership to the identity provider or operator.";
        };
        qualityGates = mkOption {
          default = {};
          type = types.attrsOf (types.submodule {
            options.conditions = mkOption {
              type = types.listOf condition;
              default = [];
              description = "Conditions to add or update by metric. Other conditions, including SonarQube defaults, remain.";
            };
          });
          description = "Custom quality gates by name.";
        };
        strict = mkOption {
          type = types.bool;
          default = false;
          description = "Remove unlisted direct project grants on projects with a permissions declaration. The caller's own administrator right and global permissions are preserved.";
        };
        interval = mkOption {
          type = types.ints.positive;
          default = 300;
          description = "Seconds between successful checks for drift.";
        };
      };
    });
  };
  config = lib.mkMerge [
    # A later withdrawal must also suppress the previous owner's declaration.
    (mkIf mesh.singleton.enable {
      idr.mesh.declarations.${name}.file = declaration;
    })
    (mkIf active {
      assertions = [
        {
          assertion = lib.all (key: valid key provision.projects.${key}) (lib.attrNames provision.projects);
          message = "Use valid SonarQube project keys and named users and groups other than Anyone on ${unit}. Public projects grant user and codeviewer implicitly.";
        }
        {
          assertion = validGroups provision.groups;
          message = "Name each SonarQube group on ${unit}. The built-in Anyone group cannot be created.";
        }
        {
          assertion = lib.all (gate: gate != "" && lib.allUnique (map (c: c.metric) provision.qualityGates.${gate}.conditions)) (lib.attrNames provision.qualityGates);
          message = "Name the SonarQube gates on ${unit} and declare each condition metric once per gate.";
        }
      ];
      idr.secrets-used = lib.attrValues credentials;
      idr.secrets-restarts-units.provision = targets;
      idr.mesh.units = lib.optional mesh.enable "provision";
      idr.network.units = lib.optional (!mesh.enable) "provision";
      systemd.services.provision = {
        description = "Reconcile SonarQube projects and access for ${unit}";
        wantedBy = lib.optional (!mesh.enable) "${unit}.service";
        wants = targets;
        after = ["${unit}.service"] ++ targets;
        partOf = ["${unit}.service"];
        serviceConfig = {
          DynamicUser = true;
          RuntimeDirectory = runtime;
          ExecStart =
            if login
            then config.systemd.lib.escapeSystemdExecArgs [bootstrap "provision" (lib.getExe pkgs.curl) url program controller]
            else "${program} ${controller} %d/auth";
          LoadCredential = lib.mapAttrsToList (name: secret: "${name}:${secret.path}") credentials;
          Restart = "on-failure";
          RestartSec = 5;
        };
      };
      idr.telemetry = mkIf telemetry.collecting {
        metrics.sonarqube-provision = {
          format = "prometheus";
          file = metrics;
        };
        alerts.idr-sonarqube.rules = lib.mapAttrsRecursive (_: lib.mkDefault) {
          IdrSonarQubeProvisionFailed = {
            expr = "idr_sonarqube_provision_failed{${own}} == 1";
            for = "2m";
            annotations.summary = "SonarQube {{ $labels.source }} cannot apply declarations on {{ $labels.machine }}.";
          };
          IdrSonarQubeProvisionSlow = {
            expr = "idr_sonarqube_provision_duration_seconds{${own}} > 30 or rate(idr_sonarqube_provision_cpu_seconds_total{${own}}[15m]) > 0.2";
            annotations.summary = "SonarQube {{ $labels.source }} takes over 30 seconds or a fifth of a CPU to reconcile on {{ $labels.machine }}.";
          };
        };
      };
    })
  ];
}
