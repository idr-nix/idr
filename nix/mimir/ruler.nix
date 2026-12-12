# The rules and the Alertmanager of a ruler, which Mimir and Loki share: Loki's
# ruler is a copy of Mimir's, reads rule files in the same layout and sends
# alerts the same way.
{
  top,
  # The application's option prefix, idr.<app>.
  app,
  # The application's name in descriptions and messages.
  name,
  # The query language of its rules.
  language,
  # The program of the application's package that checks rule files, and its
  # arguments before the files.
  lint,
  # The setting that names the Alertmanager.
  urlSetting,
  alertmanagerUrlPrefix ? "http://",
  # The settings from which the ruler takes the store of its rules, as a
  # function of the application's settings: the paths of the store's type
  # and of its local directory.
  storage,
  # Nix code of an example of the rules, in the query language.
  example,
}: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkOption types;
  cfg = config.idr.${app};
  ruler = config.idr.mesh;
  inherit (systemdPackage.stdenv.hostPlatform) system;
  pkgs = top.inputs.nixpkgs.legacyPackages.${system};
  unit = config.systemd.unitName or (baseNameOf (dirOf config.configData.rules.path));

  group = lib.mkOptionType {
    name = "ruleGroup";
    description = "rule group";
    descriptionClass = "noun";
    check = lib.isAttrs;
    merge = lib.mergeEqualOption;
  };

  # The text of each file, by tenant and namespace.
  files = lib.mapAttrs (_: lib.mapAttrs (_: groups: builtins.toJSON {groups = lib.mapAttrsToList (name: group: group // {inherit name;}) groups;})) cfg.rules;
  # A build for another platform cannot run the tool, and only writes the files.
  check = lib.optionals (pkgs.stdenv.buildPlatform.canExecute pkgs.stdenv.hostPlatform) ([(lib.getExe' cfg.package lint.program)] ++ lint.arguments);
  rulesDirectory = pkgs.runCommand "${app}-rules" {} ''
    ${pkgs.writers.writeNu "idr-ruler-rules" (builtins.readFile ./rules.nu)} ${pkgs.writeText "${app}-rules.json" (builtins.toJSON files)} "$out" ${lib.escapeShellArgs check}
  '';

  # Tenants and namespaces name the directories and files of the rules.
  badTenants = lib.filter (tenant: builtins.match "[A-Za-z0-9!._*'()-]{1,150}" tenant == null || tenant == "." || tenant == "..") (lib.attrNames cfg.rules);
  badNamespaces = lib.concatLists (lib.mapAttrsToList (tenant: namespaces: map (namespace: "${tenant}.${namespace}") (lib.filter (namespace: builtins.match "[^/]+" namespace == null || namespace == "." || namespace == "..") (lib.attrNames namespaces))) cfg.rules);

  # The ruler finds the rules only in a local store in their directory.
  store = storage cfg.settings;
  setting = path: lib.attrByPath path null cfg.settings;
  readsRules = setting store.type == "local" && setting store.directory == config.configData.rules.path;

  # What the Alertmanager's service imports.
  alertmanagerModule = alertmanager: {
    config,
    options,
    ...
  }: let
    path = "idr.${app}.alertmanager";
    target = config.idr.mesh;
    selected = target.id == alertmanager.id && ruler.ipv6Prefix != null && target.ipv6Prefix == ruler.ipv6Prefix;
    # The Alertmanager module's own port, where the service has that module.
    own = options ? idr.alertmanager.port;
  in {
    _file = "${path} of service ${unit}";
    imports = [top.self.modules.service.mesh];
    config = lib.mkMerge [
      {
        assertions = [
          {
            assertion = selected;
            message = "The service with mesh ID ${toString target.id} in mesh ${toString target.ipv6Prefix} imports the ${path}.module of ${name}'s service ${toString ruler.id}, whose id is ${alertmanager.id} in mesh ${toString ruler.ipv6Prefix}.";
          }
          {
            assertion = !own || config.idr.alertmanager.port == alertmanager.port;
            message = "The ${path} of ${name}'s service ${toString ruler.id} sends alerts to port ${toString alertmanager.port}, but idr.alertmanager.port of the service ${toString target.id} that imports its module is ${toString config.idr.alertmanager.port}.";
          }
        ];
      }
      (lib.mkIf selected {
        idr.mesh.peers.${ruler.id} = {
          inherit (alertmanager) psk;
          inbound = [
            {
              proto = "tcp";
              inherit (alertmanager) port;
            }
          ];
        };
      })
    ];
  };
in {
  _class = "service";
  imports = [top.self.modules.service.mesh];

  options.idr.${app} = {
    rules = mkOption {
      type = types.attrsOf (types.attrsOf (types.attrsOf group));
      default = {};
      example = lib.literalExpression example;
      description = ''
        Rule groups of ${name}'s ruler, by tenant, namespace and group name,
        each a group of a Prometheus rule file with ${language} expressions;
        the group's `name` is the attribute's. The ruler evaluates a tenant's
        groups on that tenant's data. The sink modules of the collectors add
        the alert groups that sources declare in `idr.telemetry`, with the
        source's name as namespace; other rules take a namespace of their
        own. A group that is defined more than once must be the same in
        each definition. Building the service checks the rules with
        `${lint.program} ${lib.concatStringsSep " " lint.arguments}`.
      '';
    };
    alertmanager = mkOption {
      type = types.nullOr (types.submodule ({config, ...}: {
        options = {
          id = mkOption {
            type = types.strMatching "[0-9a-f]{12}";
            example = "a1e100000001";
            description = "Mesh ID of the Alertmanager's service, which the ruler reaches at `<id>.mesh`.";
          };
          psk = mkOption {
            type = top.idr-lib.types.secretSource;
            description = "Source of the mesh PSK shared by ${name} and the Alertmanager. Both machines read it.";
          };
          port = mkOption {
            type = types.port;
            default = 9093;
            description = "Port of the Alertmanager's HTTP API, which takes the alerts.";
          };
          module = mkOption {
            type = types.deferredModule;
            readOnly = true;
            description = ''
              Module for the Alertmanager's service to import: it declares
              ${name} as its mesh peer with the PSK and opens `port` to it.
              Where the service has `idr.alertmanager.port`, the two must
              agree.
            '';
          };
        };
        config.module = alertmanagerModule config;
      }));
      default = null;
      description = ''
        The Alertmanager that the ruler sends the alerts of every tenant
        to, a service of the mesh, which becomes a peer of ${name}'s
        service: the default of `${lib.concatStringsSep "." urlSetting}` is
        then `${alertmanagerUrlPrefix}<id>.mesh:<port>`. Without it, an alert reaches no
        Alertmanager unless the settings name one.
      '';
    };
  };

  config = {
    assertions = [
      {
        assertion = badTenants == [] && badNamespaces == [];
        message = "idr.${app}.rules of service ${unit} has tenants or namespaces that cannot be the names of its directories and files: ${lib.concatStringsSep ", " (badTenants ++ badNamespaces)}.";
      }
      {
        assertion = readsRules || cfg.rules == {};
        message = ''idr.${app}.rules of service ${unit} has rules that ${name} would not read. They are in ${config.configData.rules.path}, which ${name} reads only with ${lib.concatStringsSep "." store.type} = "local" and ${lib.concatStringsSep "." store.directory} = "${config.configData.rules.path}" in idr.${app}.settings. Set them so, or set idr.${app}.rules = lib.mkForce {} to do without the rules, the alerts that sources declare included.'';
      }
    ];

    configData.rules.source = rulesDirectory;

    idr.${app}.settings = lib.mkIf (cfg.alertmanager != null) (lib.setAttrByPath urlSetting (lib.mkDefault "${alertmanagerUrlPrefix}${cfg.alertmanager.id}.mesh:${toString cfg.alertmanager.port}"));
    idr.mesh.peers = lib.mkIf (cfg.alertmanager != null) {${cfg.alertmanager.id}.psk = cfg.alertmanager.psk;};
  };
}
