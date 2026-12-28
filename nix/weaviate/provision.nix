{
  top,
  enabled,
  rbac,
}: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkOption mkIf types;
  inherit (config.idr) mesh telemetry;
  inherit (config.idr.weaviate) provision cluster settings port;
  unit = config.systemd.unitName;
  inherit (systemdPackage.stdenv.hostPlatform) system;
  pkgs = top.inputs.nixpkgs.legacyPackages.${system};
  program = lib.getExe top.self.packages.${system}.idr-weaviate-provision;
  active = provision != null;
  name = "weaviate-provision";
  runtime = "${name}-${unit}";
  metrics = "/run/${runtime}/metrics.prom";
  own = ''source=${builtins.toJSON unit},endpoint="files"'';
  json = (pkgs.formats.json {}).type;
  assignments = description:
    mkOption {
      inherit description;
      default = {};
      type = types.attrsOf (types.listOf types.nonEmptyStr);
    };
  allGrants = lib.concatMap lib.attrValues (lib.attrValues provision.grants);
  validGrant = role:
    !lib.elem role ["root" "read-only"]
    && (!provision.strict || provision.roles ? ${role} || lib.elem role ["viewer" "admin"]);
  validRole = role:
    builtins.match "[A-Za-z][-_0-9A-Za-z]{0,63}" role
    != null
    && !lib.elem role ["root" "read-only" "viewer" "admin"];
  validCollection = name: let
    entry = provision.collections.${name};
    properties = entry.properties or [];
    propertyNames = map (p: p.name or null) properties;
  in
    builtins.match "[A-Z][_0-9A-Za-z]{0,254}" name
    != null
    && (entry.class or name) == name
    && lib.isList properties
    && lib.all (n: lib.isString n && n != "") propertyNames
    && lib.allUnique propertyNames;
  desired = pkgs.writeText "weaviate-resources.json" (builtins.toJSON (
    if active
    then {
      inherit (provision) collections roles grants strict;
    }
    else null
  ));
  declaration =
    if !active
    then desired
    else
      pkgs.runCommand "weaviate-declaration.json" {} ''
        ${lib.getExe pkgs.jq} --slurpfile api ${pkgs.weaviate.src}/openapi-specs/schema.json \
          '.permissionSchema = $api[0].definitions.Permission.properties' ${desired} > "$out"
        ${lib.optionalString (pkgs.stdenv.buildPlatform.canExecute pkgs.stdenv.hostPlatform) ''${program} --check "$out"''}
      '';
  configuredNames = lib.concatMap (field:
    if settings ? ${field}
    then lib.splitString "," settings.${field}
    else []);
  inheritedUsers =
    configuredNames
    ["EXPERIMENTAL_AUTHORIZATION_RBAC_READONLY_USERS" "EXPERIMENTAL_AUTHORIZATION_RBAC_ADMIN_USERS"];
  inheritedGroups = configuredNames ["AUTHORIZATION_RBAC_ROOT_GROUPS" "AUTHORIZATION_RBAC_READONLY_GROUPS" "EXPERIMENTAL_AUTHORIZATION_RBAC_READONLY_ROOT_GROUPS"];
  controller = pkgs.writeText "weaviate-provision.json" (builtins.toJSON {
    inherit declaration port;
    inherit (provision) interval;
    metrics =
      if telemetry.collecting
      then metrics
      else null;
    check = lib.optionals cluster.enable mesh.declarations.${name}.check;
    lease =
      if cluster.enable
      then "/run/idr-mesh/leases/${name}.json"
      else null;
  });
in {
  _class = "service";
  key = toString ./provision.nix;
  options.idr.weaviate.provision = mkOption {
    default = null;
    description = "Reconcile collections and access through the local Weaviate API. Null leaves all resources to the operator.";
    type = types.nullOr (types.submodule {
      options = {
        apiKey = mkOption {
          type = top.idr-lib.types.secret;
          description = "API key of an existing account allowed to read and apply the declared resources. Strict mode requires a root user.";
        };
        collections = mkOption {
          type = types.attrsOf (types.attrsOf json);
          default = {};
          description = "Weaviate schema objects keyed by class name. Create missing collections, add properties and update declared settings. No collection or property is deleted.";
        };
        roles = mkOption {
          default = {};
          type = types.attrsOf (types.submodule {
            options.permissions = mkOption {
              type = types.listOf (types.attrsOf json);
              description = "Exact list of permissions in the Weaviate role API format.";
            };
          });
          description = "Custom roles by name.";
        };
        grants = {
          db = assignments "Direct roles per database user, including static API key users. An empty list revokes the user's API-managed grants.";
          oidc = assignments "Direct roles per OIDC user. An empty list revokes the user's API-managed grants.";
          groups = assignments "Direct roles per OIDC group. An empty list revokes the group's API-managed grants.";
        };
        strict = mkOption {
          type = types.bool;
          default = false;
          description = "Remove undeclared API-managed role assignments and custom roles across the database. Collections, data and environment-managed roles are preserved.";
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
    # Publish the withdrawal too, so an older member cannot restore access
    # after a deployment has stopped managing it.
    (mkIf cluster.enable {
      idr.mesh.declarations.${name} = {
        file = declaration;
        lease =
          if active
          then name
          else null;
      };
    })
    (mkIf active {
      assertions = [
        {
          assertion = rbac || (!provision.strict && provision.roles == {} && allGrants == []);
          message = "Enable Weaviate RBAC on ${unit} for roles, grants and strict provisioning.";
        }
        {
          assertion = !provision.strict || !(enabled (settings.NAMESPACES_ENABLED or false));
          message = "Strict provisioning on ${unit} needs a complete view of role assignments. Disable it when Weaviate namespaces are enabled.";
        }
        {
          assertion = !lib.any (user: provision.strict || provision.grants.db ? ${user} || provision.grants.oidc ? ${user}) inheritedUsers;
          message = "For Weaviate ${unit}, avoid granting viewer or admin through EXPERIMENTAL_AUTHORIZATION_RBAC_READONLY_USERS or EXPERIMENTAL_AUTHORIZATION_RBAC_ADMIN_USERS to users with provisioned grants. In strict mode declare all such grants in provision.grants.";
        }
        {
          assertion = provision.grants.oidc == {} || enabled (settings.AUTHENTICATION_OIDC_ENABLED or false);
          message = "Weaviate ${unit} can read and change OIDC user grants only with OIDC authentication enabled.";
        }
        {
          assertion = !lib.any (group: (provision.grants.groups.${group} or []) != []) inheritedGroups;
          message = "Weaviate ${unit} cannot grant roles to groups managed by the root and read-only settings.";
        }
        {
          assertion = lib.all validCollection (lib.attrNames provision.collections);
          message = "In Weaviate ${unit} use collection names starting with a capital letter that match the class, and a list of properties with distinct names.";
        }
        {
          assertion = !lib.any (entry: entry ? replicationConfig.asyncEnabled) (lib.attrValues provision.collections);
          message = "Omit replicationConfig.asyncEnabled from Weaviate ${unit} collections. The server derives it from the replication factor and global settings.";
        }
        {
          assertion = lib.all validRole (lib.attrNames provision.roles);
          message = "In Weaviate ${unit} use custom role names of at most 64 letters, digits, dashes or underscores, starting with a letter. Built-in roles are reserved.";
        }
        {
          assertion = lib.all (roles: lib.allUnique roles && lib.all validGrant roles) allGrants;
          message = "In Weaviate ${unit} grant distinct roles other than root and read-only. In strict mode declare every custom role you grant.";
        }
      ];
      idr.secrets-used = [provision.apiKey];
      idr.secrets-restarts-units.provision = [provision.apiKey.restartTarget];
      idr.mesh.units = lib.optional mesh.enable "provision";
      idr.network.units = lib.optional (!mesh.enable) "provision";
      systemd.services.provision = {
        description = "Reconcile Weaviate ${unit} collections and access";
        wantedBy = lib.optional (!mesh.enable) "${unit}.service";
        wants = [provision.apiKey.restartTarget];
        after = ["${unit}.service" provision.apiKey.restartTarget];
        partOf = ["${unit}.service"];
        serviceConfig = {
          DynamicUser = true;
          RuntimeDirectory = runtime;
          ExecStart = "${program} ${controller} %d/api-key";
          LoadCredential = ["api-key:${provision.apiKey.path}"];
          Restart = "on-failure";
          RestartSec = 5;
        };
      };
      idr.telemetry = mkIf telemetry.collecting {
        metrics.weaviate-provision = {
          format = "prometheus";
          file = metrics;
        };
        alerts.idr-weaviate.rules = lib.mapAttrsRecursive (_: lib.mkDefault) {
          IdrWeaviateProvisionFailed = {
            expr = "idr_weaviate_provision_failed{${own}} == 1";
            for = "2m";
            annotations.summary = "Weaviate {{ $labels.source }} cannot apply its declarations on {{ $labels.machine }}.";
          };
          IdrWeaviateProvisionSlow = {
            expr = "idr_weaviate_provision_duration_seconds{${own}} > 30 or rate(idr_weaviate_provision_cpu_seconds_total{${own}}[15m]) > 0.2";
            annotations.summary = "Weaviate {{ $labels.source }} takes over 30 seconds or a fifth of a CPU to reconcile on {{ $labels.machine }}.";
          };
        };
      };
    })
  ];
}
