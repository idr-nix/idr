# The rules and the Alertmanager of Mimir's ruler.
top: {
  config,
  lib,
  systemdPackage,
  ...
}: let
  inherit (lib) mkOption types;
  cfg = config.idr.mimir;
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
  # Mimir's ruler parses experimental functions too. `rules check` would also
  # refuse recording rules without a colon in their names, which the ruler
  # takes.
  # A build for another platform cannot run the tool, and only writes the files.
  check = lib.optionals (pkgs.stdenv.buildPlatform.canExecute pkgs.stdenv.hostPlatform) [(lib.getExe' cfg.package "mimirtool") "rules" "lint" "--dry-run" "--enable-experimental-functions"];
  rulesDirectory = pkgs.runCommand "mimir-rules" {} ''
    ${pkgs.writers.writeNu "idr-ruler-rules" (builtins.readFile ./rules.nu)} ${pkgs.writeText "mimir-rules.json" (builtins.toJSON files)} "$out" ${lib.escapeShellArgs check}
  '';

  # Tenants and namespaces name the directories and files of the rules.
  badTenants = lib.filter (tenant: builtins.match "[A-Za-z0-9!._*'()-]{1,150}" tenant == null || tenant == "." || tenant == "..") (lib.attrNames cfg.rules);
  badNamespaces = lib.concatLists (lib.mapAttrsToList (tenant: namespaces: map (namespace: "${tenant}.${namespace}") (lib.filter (namespace: builtins.match "[^/]+" namespace == null || namespace == "." || namespace == "..") (lib.attrNames namespaces))) cfg.rules);

  # The ruler finds the rules only in a local store in their directory.
  storage = cfg.settings.ruler_storage or {};
  readsRules = (storage.backend or null) == "local" && (storage.local.directory or null) == config.configData.rules.path;

  # What the Alertmanager's service imports.
  alertmanagerModule = alertmanager: {
    config,
    options,
    ...
  }: let
    path = "idr.mimir.alertmanager";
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
            message = "The service with mesh ID ${toString target.id} in mesh ${toString target.ipv6Prefix} imports the ${path}.module of Mimir's service ${toString ruler.id}, whose id is ${alertmanager.id} in mesh ${toString ruler.ipv6Prefix}.";
          }
          {
            assertion = !own || config.idr.alertmanager.port == alertmanager.port;
            message = "The ${path} of Mimir's service ${toString ruler.id} sends alerts to port ${toString alertmanager.port}, but idr.alertmanager.port of the service ${toString target.id} that imports its module is ${toString config.idr.alertmanager.port}.";
          }
        ];
      }
      (lib.mkIf selected {
        idr.mesh.peers.${ruler.id} = {
          inherit (alertmanager) psk;
          inbound.alertmanager = {
            proto = "tcp";
            inherit (alertmanager) port;
          };
        };
      })
    ];
  };
in {
  _class = "service";

  options.idr.mimir = {
    readsRules = mkOption {
      type = types.bool;
      readOnly = true;
      internal = true;
      description = "Whether this ruler reads the rule files deployed by IDR.";
    };
    rules = mkOption {
      type = types.attrsOf (types.attrsOf (types.attrsOf group));
      default = {};
      example = lib.literalExpression ''
        {
          anonymous.operations.disks.rules = [
            {
              alert = "DiskAlmostFull";
              expr = "node_filesystem_avail_bytes / node_filesystem_size_bytes < 0.05";
              for = "15m";
              labels.severity = "page";
            }
          ];
        }
      '';
      description = ''
        Rule groups of Mimir's ruler, by tenant, namespace and group name,
        each a group of a Prometheus rule file with PromQL expressions;
        the group's `name` is the attribute's. The ruler evaluates a tenant's
        groups on that tenant's data. The sink modules of the collectors add
        the alert groups that sources declare in `idr.telemetry`, with the
        source's name as namespace; other rules take a namespace of their
        own. A group that is defined more than once must be the same in
        each definition. Building the service checks the rules with
        `mimirtool rules lint --dry-run --enable-experimental-functions`.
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
            description = "Source of the mesh PSK shared by Mimir and the Alertmanager. Both machines read it.";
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
              Mimir as its mesh peer with the PSK and opens `port` to it.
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
        to, a service of the mesh, which becomes a peer of Mimir's
        service: the default of `limits.ruler_alertmanager_client_config.alertmanager_url` is
        then `dns+http://<id>.mesh:<port>`. Without it, an alert reaches no
        Alertmanager unless the settings name one.
      '';
    };
  };

  config = {
    assertions = [
      {
        assertion = badTenants == [] && badNamespaces == [];
        message = "idr.mimir.rules of service ${unit} has tenants or namespaces that cannot be the names of its directories and files: ${lib.concatStringsSep ", " (badTenants ++ badNamespaces)}.";
      }
      {
        assertion = readsRules || cfg.rules == {};
        message = ''idr.mimir.rules of service ${unit} has rules that Mimir would not read. They are in ${config.configData.rules.path}, which Mimir reads only with ruler_storage.backend = "local" and ruler_storage.local.directory = "${config.configData.rules.path}" in idr.mimir.settings. Set them so, or set idr.mimir.rules = lib.mkForce {} to do without the rules, the alerts that sources declare included.'';
      }
    ];

    idr.mimir.readsRules = readsRules;
    configData.rules.source = rulesDirectory;

    idr.mimir.settings = lib.mkIf (ruler.enable && cfg.alertmanager != null) {limits.ruler_alertmanager_client_config.alertmanager_url = lib.mkDefault "dns+http://${cfg.alertmanager.id}.mesh:${toString cfg.alertmanager.port}";};
    idr.mesh.peers = lib.mkIf (ruler.enable && cfg.alertmanager != null) {${cfg.alertmanager.id}.psk = cfg.alertmanager.psk;};
  };
}
