# What the provisioner applies through Grafana's API: folders, dashboards,
# alerting resources, app plugins' settings and data source correlations,
# with their options, checks and the bundle that it reads. The alerting and
# plugin files keep Grafana's provisioning format, which idr turns into the
# bodies of Grafana's API here.
{
  top,
  lib,
  pkgs,
  cfg,
  unit,
  instance,
  # The data sources that Grafana provisions, as entries of its format.
  provisionedDatasources,
  # The name of the unit's credential of a secret.
  credentialOf,
}: let
  inherit (lib) mkOption types;
  inherit (top.idr-lib) isSecret;
  root = cfg.provisioning.folder;
  validUid = uid: builtins.match "[A-Za-z0-9_-]{1,40}" uid != null;
  isObject = value: lib.isAttrs value && !(value ? outPath) && !(isSecret value);
  # A secret becomes the name of the credential that holds it, which the
  # provisioner reads.
  placeheld = value:
    if isSecret value
    then {__idr_secret = credentialOf value;}
    else if isObject value
    then lib.mapAttrs (_: placeheld) value
    else if lib.isList value
    then map placeheld value
    else value;
  hashed = text: "idr-${builtins.substring 0 12 (builtins.hashString "sha256" text)}";

  provisioner = pkgs.callPackage ./provisioner {};
  # Rendering runs where the machine is built.
  renderer = pkgs.buildPackages.callPackage ./provisioner {};

  entries = kind: key: cfg.provision.${kind}.${key} or [];

  # Folders, the root first and each parent before its children.
  rootFolder = {
    inherit (root) uid title permissions;
    parent = null;
  };
  declaredFolders =
    lib.mapAttrsToList (uid: folder: {
      inherit uid;
      inherit (folder) title parent permissions;
    })
    cfg.folders;
  titled = lib.groupBy (folder: folder.title) ([rootFolder] ++ declaredFolders);
  # A rule group names its folder by title, as Grafana's files do; a title
  # that no declared folder has makes a folder below the root.
  folderOfTitle = title:
    if titled ? ${title}
    then (lib.head titled.${title}).uid
    else hashed "alerting/${title}";
  groups = entries "alerting" "groups";
  implicitFolders = map (title: {
    uid = folderOfTitle title;
    inherit title;
    parent = root.uid;
    permissions = [];
  }) (lib.unique (lib.filter (title: !(titled ? ${title})) (map (group: group.folder or "") groups)));
  allFolders = [rootFolder] ++ declaredFolders ++ implicitFolders;
  byUid = lib.listToAttrs (map (folder: lib.nameValuePair folder.uid folder) allFolders);
  # The depth of a folder, or null when its parents are unknown or circular.
  depth = seen: uid:
    if uid == null
    then 0
    else if lib.elem uid seen || !(byUid ? ${uid})
    then null
    else let
      above = depth (seen ++ [uid]) byUid.${uid}.parent;
    in
      if above == null
      then null
      else above + 1;
  unplaced = lib.filter (folder: depth [] folder.uid == null) allFolders;
  ambiguous = lib.filter (folder: !lib.allUnique (map (entry: entry.role) (lib.unique folder.permissions))) allFolders;
  orderedFolders = lib.sort (a: b: depth [] a.uid < depth [] b.uid) allFolders;
  levels = {
    View = 1;
    Edit = 2;
    Admin = 4;
  };
  folderPermissions = mkOption {
    type = types.listOf (types.submodule {
      options = {
        role = mkOption {
          type = types.enum ["Viewer" "Editor"];
          description = "The organization's role that the permission is for.";
        };
        permission = mkOption {
          type = types.enum (lib.attrNames levels);
          description = "What the role may do in the folder.";
        };
      };
    });
    default = [];
    example = [
      {
        role = "Viewer";
        permission = "View";
      }
    ];
    description = "The folder's direct permissions, one for each role. These replace all direct grants, including those to users and teams. Inherited permissions and administrators' access remain.";
  };

  datasourceInfo = lib.listToAttrs (map (datasource:
    lib.nameValuePair datasource.uid {
      inherit (datasource) uid;
      name = datasource.name or datasource.uid;
      type = datasource.type or "";
    }) (lib.filter (datasource: datasource ? uid) provisionedDatasources));
  unknownInputs = lib.concatLists (lib.mapAttrsToList (uid: dashboard:
    lib.concatLists (lib.mapAttrsToList (name: input: map (datasource: "${uid}.inputs.${name}: ${datasource}") (lib.filter (datasource: !(datasourceInfo ? ${datasource})) input.datasources)) dashboard.inputs))
  cfg.dashboards);
  mixedInputs = lib.concatLists (lib.mapAttrsToList (uid: dashboard:
    lib.mapAttrsToList (name: _: "${uid}.inputs.${name}") (lib.filterAttrs (_: input: lib.length (lib.unique (map (datasource: datasourceInfo.${datasource}.type or "") input.datasources)) > 1) dashboard.inputs))
  cfg.dashboards);
  unboundInputs = lib.concatLists (lib.mapAttrsToList (uid: dashboard:
    lib.mapAttrsToList (name: _: "${uid}.inputs.${name}") (lib.filterAttrs (_: input: input.datasources == [] && !input.optional) dashboard.inputs))
  cfg.dashboards);
  misplacedDashboards = lib.attrNames (lib.filterAttrs (_: dashboard: dashboard.folder != null && !(byUid ? ${dashboard.folder})) cfg.dashboards);

  # Grafana's alerting files, as bodies of its provisioning API. Every file
  # is of the organization 1.
  alertingKeys = ["apiVersion" "contactPoints" "policies" "templates" "muteTimes" "groups"];
  refusedAlerting = lib.subtractLists alertingKeys (lib.attrNames cfg.provision.alerting);
  otherOrgs =
    lib.filter (entry: (entry.orgId or 1) != 1) (lib.concatMap (key: entries "alerting" key) ["contactPoints" "policies" "templates" "muteTimes" "groups"])
    ++ lib.filter (entry: (entry.org_id or 1) != 1) (entries "plugins" "apps");
  contactPoints = lib.concatMap (point:
    lib.imap0 (index: receiver: {
      uid = receiver.uid or (hashed "contact-point/${point.name}/${toString index}");
      inherit (point) name;
      inherit (receiver) type;
      settings = receiver.settings or {};
      disableResolveMessage = receiver.disableResolveMessage or false;
    })
    (point.receivers or []))
  (entries "alerting" "contactPoints");
  policies = entries "alerting" "policies";
  intervalOf = interval:
    if lib.isInt interval
    then interval
    else top.idr-lib.seconds interval;
  ruleGroups =
    map (group: let
      folderUid = folderOfTitle (group.folder or "");
      alert = declared:
        removeAttrs declared ["keepFiringFor" "missing_series_evals_to_resolve" "dashboardUid" "panelId"]
        // lib.optionalAttrs (declared ? keepFiringFor) {keep_firing_for = declared.keepFiringFor;}
        // lib.optionalAttrs (declared ? missing_series_evals_to_resolve) {missingSeriesEvalsToResolve = declared.missing_series_evals_to_resolve;}
        // lib.optionalAttrs (declared ? dashboardUid) {annotations = (declared.annotations or {}) // {__dashboardUid__ = declared.dashboardUid;} // lib.optionalAttrs (declared ? panelId) {__panelId__ = toString declared.panelId;};}
        // {
          noDataState = declared.noDataState or "NoData";
          execErrState = declared.execErrState or "Error";
          folderUID = folderUid;
          ruleGroup = group.name;
          orgID = 1;
        };
      # Grafana keeps none of these for a recording rule. The provisioner
      # would miss them and write the group again at every pass.
      rule = declared:
        if declared.record or null == null
        then alert declared
        else
          removeAttrs (alert declared) ["condition" "noDataState" "execErrState" "for" "keep_firing_for" "notification_settings" "missingSeriesEvalsToResolve"]
          // {
            record =
              removeAttrs declared.record ["targetDatasourceUid"]
              // lib.optionalAttrs (declared.record ? targetDatasourceUid) {target_datasource_uid = declared.record.targetDatasourceUid;};
          };
    in {
      inherit folderUid;
      group = group.name;
      body = {
        title = group.name;
        inherit folderUid;
        interval = intervalOf (group.interval or "1m");
        rules = map rule (group.rules or []);
      };
    })
    groups;
  plugins = map (app: {
    id = app.type;
    body =
      {
        enabled = !(app.disabled or false);
        jsonData = app.jsonData or {};
      }
      // lib.optionalAttrs (app ? secureJsonData) {inherit (app) secureJsonData;};
  }) (entries "plugins" "apps");
  correlations = lib.concatMap (datasource:
    map (correlation: {
      sourceUID = datasource.uid;
      body = correlation // {type = correlation.type or correlation.config.type or "query";};
    }) (datasource.correlations or []))
  provisionedDatasources;

  disabled = value: lib.elem value [false 0 "0" "f" "F" "false" "False" "FALSE"];
  spec = {
    manager = root.uid;
    inherit (cfg.provisioning) primaryOrganization organizations;
    newLayouts = !disabled (cfg.settings.feature_toggles.dashboardNewLayouts or true);
    datasources = lib.attrValues datasourceInfo;
    folders = map (folder:
      folder
      // {
        permissions =
          map (entry: {
            inherit (entry) role;
            permission = levels.${entry.permission};
          })
          folder.permissions;
      })
    orderedFolders;
    dashboards =
      lib.mapAttrsToList (uid: dashboard: {
        inherit uid;
        inherit (dashboard) file folder allowEdits sourcePath constants;
        inputs = lib.mapAttrs (_: input: {inherit (input) datasources label;}) dashboard.inputs;
      })
      cfg.dashboards;
    templates = map (template: {inherit (template) name template;}) (entries "alerting" "templates");
    contactPoints = placeheld contactPoints;
    muteTimings = map (timing: removeAttrs timing ["orgId"]) (entries "alerting" "muteTimes");
    policies =
      if policies == []
      then null
      else removeAttrs (lib.head policies) ["orgId"];
    inherit ruleGroups;
    plugins = placeheld plugins;
    inherit correlations;
  };
  bundle = pkgs.runCommand "grafana-${instance}-bundle.json" {} ''
    ${lib.getExe renderer} render ${pkgs.writeText "grafana-${instance}-resources.json" (builtins.toJSON spec)} $out
  '';
in {
  inherit provisioner bundle;

  options = {
    provisioning = {
      primaryOrganization = mkOption {
        type = types.nullOr types.nonEmptyStr;
        default = null;
        description = "Name for organization 1, where IDR provisions dashboards. Null keeps its existing name.";
      };
      organizations = mkOption {
        type = types.listOf types.nonEmptyStr;
        default = [];
        apply = lib.unique;
        description = "Additional Grafana organizations to create by name. Removing a name leaves the organization and its data intact.";
      };
      folder = {
        uid = mkOption {
          type = types.str;
          default = "provisioned";
          description = "Uid of the root folder, the default parent of the provisioned folders and dashboards. It also names the provisioner as their manager, and keeps what it applied besides them.";
        };
        title = mkOption {
          type = types.str;
          default = "Provisioned";
          description = "Title of the root folder.";
        };
        permissions = folderPermissions;
      };
      interval = mkOption {
        type = top.idr-lib.types.timeSpan;
        default = "10m";
        description = "Time between two passes of the provisioner, which also undo edits through the API and restore what was removed by hand.";
      };
    };

    folders = mkOption {
      type = types.attrsOf (types.submodule {
        options = {
          title = mkOption {
            type = types.str;
            description = "The folder's title.";
          };
          parent = mkOption {
            type = types.nullOr types.str;
            default = root.uid;
            defaultText = lib.literalExpression "config.idr.grafana.provisioning.folder.uid";
            description = "Uid of the folder that holds this one, the root folder by default; at the top level when null.";
          };
          permissions = folderPermissions;
        };
      });
      default = {};
      description = "Folders by uid, of letters, digits, `_` and `-` up to 40 characters.";
    };

    dashboards = mkOption {
      type = types.attrsOf (types.submodule ({name, ...}: {
        options = {
          file = mkOption {
            type = types.path;
            example = lib.literalExpression "./dashboards/node.json";
            description = "The dashboard: Grafana's classic JSON model, or a resource of `dashboard.grafana.app/v2beta1` or `v2`. Its uid is the attribute's name.";
          };
          folder = mkOption {
            type = types.nullOr types.str;
            default = root.uid;
            defaultText = lib.literalExpression "config.idr.grafana.provisioning.folder.uid";
            description = "Uid of the folder of the dashboard, the root folder by default; at the top level when null.";
          };
          allowEdits = mkOption {
            type = types.bool;
            default = false;
            description = "Whether users may change the dashboard until its declaration changes; otherwise the UI shows it as read-only and offers to save a copy.";
          };
          inputs = mkOption {
            type = types.attrsOf (types.submodule {
              options = {
                datasources = mkOption {
                  type = types.listOf types.str;
                  description = "Uids of the data sources that the input offers, of one type, the first selected.";
                };
                optional = mkOption {
                  type = types.bool;
                  default = false;
                  description = "Whether the input may offer no data source.";
                };
                label = mkOption {
                  type = types.nullOr types.str;
                  default = null;
                  description = "Label of the input's variable.";
                };
              };
            });
            default = {};
            description = ''
              Data source variables that idr writes into the dashboard by
              name, in place of the dashboard's own variables of the same
              names: hidden with one data source, a selector with several.
              The dashboard refers to its data sources by these variables,
              by its own data source variables, or by uid.
            '';
          };
          constants = mkOption {
            type = types.attrsOf types.str;
            default = {};
            description = "Hidden constant variables that idr writes into the dashboard.";
          };
          sourcePath = mkOption {
            type = types.str;
            default = "idr.grafana.dashboards.${name}";
            description = "Where the dashboard is declared, which Grafana shows on it.";
          };
        };
      }));
      default = {};
      example = lib.literalExpression ''
        {
          node = {
            file = ./dashboards/node.json;
            inputs.metrics.datasources = ["metrics"];
          };
        }
      '';
      description = "Dashboards by uid, of letters, digits, `_` and `-` up to 40 characters.";
    };
  };

  assertions = [
    {
      assertion = lib.all validUid ([root.uid] ++ lib.attrNames cfg.folders ++ lib.attrNames cfg.dashboards) && !(cfg.folders ? ${root.uid});
      message = "idr.grafana of service ${unit}: the uids of folders and dashboards consist of letters, digits, `_` and `-`, at most 40, and no folder takes the root folder's uid ${root.uid}.";
    }
    {
      assertion = unplaced == [];
      message = "idr.grafana.folders of service ${unit}: ${lib.concatMapStringsSep ", " (folder: folder.uid) unplaced} have a parent that is unknown or contains them.";
    }
    {
      assertion = ambiguous == [];
      message = "idr.grafana of service ${unit}: the folders ${lib.concatMapStringsSep ", " (folder: folder.uid) ambiguous} give a role several permissions, of which Grafana keeps one.";
    }
    {
      assertion = misplacedDashboards == [];
      message = "idr.grafana.dashboards of service ${unit}: ${lib.concatStringsSep ", " misplacedDashboards} name a folder that is not declared.";
    }
    {
      assertion = unknownInputs == [];
      message = "idr.grafana.dashboards of service ${unit}: inputs name data sources that Grafana does not provision: ${lib.concatStringsSep ", " unknownInputs}.";
    }
    {
      assertion = mixedInputs == [];
      message = "idr.grafana.dashboards of service ${unit}: an input offers data sources of one type: ${lib.concatStringsSep ", " mixedInputs}.";
    }
    {
      assertion = unboundInputs == [];
      message = "idr.grafana.dashboards of service ${unit}: these inputs offer no data source: ${lib.concatStringsSep ", " unboundInputs}. Read a tenant that receives their signal, leave the dashboard out, or make the input optional where it comes from.";
    }
    {
      assertion = refusedAlerting == [];
      message = "idr.grafana.provision.alerting of service ${unit}: ${lib.concatStringsSep ", " refusedAlerting} are not taken: what the file no longer declares is removed.";
    }
    {
      assertion = otherOrgs == [] && lib.length policies <= 1;
      message = "idr.grafana.provision of service ${unit}: alerting and plugins are provisioned in the organization 1 only, with one notification policy tree.";
    }
    {
      assertion = lib.all (group: lib.isString (group.folder or null) && group.folder != "") groups;
      message = "idr.grafana.provision.alerting of service ${unit}: each group names its folder by title in `folder`.";
    }
    {
      assertion = lib.all (group: lib.isInt (group.interval or 60) || builtins.match "[0-9]+[smhd]" group.interval != null) groups;
      message = "idr.grafana.provision.alerting of service ${unit}: give each group's interval as a number of seconds or as a span such as 1m.";
    }
  ];
}
