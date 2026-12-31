# The data sources of idr.grafana: Grafana's entries for the backends, with
# the links between their signals, and the module that each backend imports.
{
  top,
  lib,
  pkgs,
  # The service's own idr.grafana, mesh and unit.
  cfg,
  mesh,
  unit,
}: let
  inherit (lib) mkDefault mkOption types;
  inherit
    (top.idr-lib.types.jsonMergedBy {
      key = _: null;
      atomTypes = [top.idr-lib.types.settingsSecret];
    })
    json
    ;

  kinds = {
    loki = {
      port = 3100;
      type = "loki";
      path = "";
    };
    # Mimir answers Prometheus queries below /prometheus.
    mimir = {
      port = 8080;
      type = "prometheus";
      path = "/prometheus";
    };
    # The port that answers queries; collectors send to another.
    tempo = {
      port = 3200;
      type = "tempo";
      path = "";
    };
    pyroscope = {
      port = 4040;
      type = "grafana-pyroscope-datasource";
      path = "";
    };
    alertmanager = {
      port = 9093;
      type = "alertmanager";
      path = "";
    };
  };
  endpointId = datasource:
    if datasource.queryGateway == null
    then datasource.id
    else datasource.queryGateway;
  urlOf = datasource: "http://${endpointId datasource}.mesh:${toString datasource.port}${kinds.${datasource.kind}.path}";
  userOf = name: datasource:
    top.idr-lib.secretFrom "${unit}-datasource-${name}-user" (top.idr-lib.passwordUser pkgs datasource.password);

  # Check the merged provisioning file. Both settings and provision.datasources
  # can change where Grafana sends a password.
  displaced = provisioned: let
    entries = lib.groupBy (entry: entry.uid) (lib.filter (entry: lib.isString (entry.uid or null)) provisioned);
    sameSecret = expected: value: top.idr-lib.isSecret value && value.path == expected.path;
    matches = name: datasource: let
      candidates = entries.${name} or [];
      entry = lib.head candidates;
    in
      lib.length candidates
      == 1
      && (entry.type or null) == kinds.${datasource.kind}.type
      && (entry.url or null) == urlOf datasource
      && (entry.orgId or 1) == 1
      && (entry.access or "proxy") == "proxy"
      && (entry.editable or false) == false
      && (entry.basicAuth or false) == true
      && sameSecret (userOf name datasource) (entry.basicAuthUser or null)
      && sameSecret datasource.password (entry.secureJsonData.basicAuthPassword or null);
  in
    lib.attrNames (lib.filterAttrs (name: datasource: datasource.password != null && !(matches name datasource)) cfg.datasources);

  # The data source that a link of another one leads to: the first of a kind.
  firstOf = kind: let
    names = lib.attrNames (lib.filterAttrs (_: datasource: datasource.kind == kind) cfg.datasources);
  in
    if names == []
    then null
    else lib.head names;
  # The labels that every signal carries, which the collector sets.
  correlation = [{key = "source";} {key = "machine";}];

  defaults = name: datasource: let
    inherit (datasource) kind;
    loki = firstOf "loki";
    mimir = firstOf "mimir";
    tempo = firstOf "tempo";
    pyroscope = firstOf "pyroscope";
  in
    lib.mkMerge [
      {
        uid = name;
        inherit (kinds.${kind}) type;
        name = mkDefault name;
        access = mkDefault "proxy";
        url = mkDefault (urlOf datasource);
      }
      (lib.mkIf (kind != "alertmanager" || datasource.queryGateway == null) {
        jsonData.httpHeaderName1 = mkDefault "X-Scope-OrgID";
        secureJsonData.httpHeaderValue1 = mkDefault datasource.tenant;
      })
      (lib.mkIf (datasource.password != null) {
        basicAuth = true;
        basicAuthUser = userOf name datasource;
        secureJsonData.basicAuthPassword = datasource.password;
      })
      (lib.mkIf (kind == "tempo") {
        jsonData = {
          tracesToLogsV2 = lib.mkIf (loki != null) {
            datasourceUid = mkDefault loki;
            filterByTraceID = mkDefault true;
            tags = mkDefault correlation;
          };
          tracesToMetrics = lib.mkIf (mimir != null) {
            datasourceUid = mkDefault mimir;
            tags = mkDefault correlation;
          };
          tracesToProfiles = lib.mkIf (pyroscope != null) {
            datasourceUid = mkDefault pyroscope;
            tags = mkDefault correlation;
          };
        };
      })
      (lib.mkIf (kind == "loki" && tempo != null) {
        jsonData.derivedFields = mkDefault [
          {
            name = "trace_id";
            matcherType = "label";
            matcherRegex = "trace_id";
            datasourceUid = tempo;
            url = "\${__value.raw}";
          }
        ];
      })
      (lib.mkIf (kind == "mimir") {
        jsonData = {
          prometheusType = mkDefault "Mimir";
          exemplarTraceIdDestinations = lib.mkIf (tempo != null) (mkDefault [
            {
              name = "trace_id";
              datasourceUid = tempo;
            }
          ]);
        };
      })
      (lib.mkIf (kind == "alertmanager") {
        jsonData = {
          implementation = mkDefault "prometheus";
          handleGrafanaManagedAlerts = mkDefault false;
        };
      })
    ];

  # What the backend's service imports.
  backendModule = name: datasource: {
    config,
    options,
    ...
  }: let
    path = "idr.grafana.datasources.${name}";
    target = config.idr.mesh;
    selected = target.id == datasource.id && mesh.ipv6Prefix != null && target.ipv6Prefix == mesh.ipv6Prefix;
    # The backend module's own port, where the backend has such a module.
    own = options ? idr.${datasource.kind}.port;
    gated = datasource.queryGateway != null;
    # Alertmanager has no tenants.
    tenanted = datasource.kind != "alertmanager";
  in {
    _file = "${path} of service ${unit}";
    imports =
      [top.self.modules.service.mesh]
      ++ lib.optional gated (lib.modules.importApply ./query-gateway.nix {
        inherit top tenanted;
        inherit (datasource) kind;
      });
    config = lib.mkMerge [
      {
        assertions = [
          {
            assertion = selected;
            message = "The service with mesh ID ${toString target.id} in mesh ${toString target.ipv6Prefix} imports the ${path}.module of Grafana's service ${mesh.id}, whose id is ${datasource.id} in mesh ${toString mesh.ipv6Prefix}.";
          }
          {
            assertion = gated || !own || config.idr.${datasource.kind}.port == datasource.port;
            message = "Grafana's ${path} of service ${mesh.id} connects to port ${toString datasource.port}, but idr.${datasource.kind}.port of the service ${toString target.id} that imports its module is ${toString config.idr.${datasource.kind}.port}.";
          }
          {
            assertion = !gated || own;
            message = "Grafana's ${path} sets queryGateway, which only the services of idr's Loki, Mimir, Tempo, Pyroscope and Alertmanager modules provide.";
          }
          {
            assertion = gated || datasource.password == null;
            message = "Grafana's ${path} sets a password, which only a queryGateway asks for.";
          }
        ];
      }
      (lib.mkIf (selected && !gated) {
        idr.mesh.peers.${mesh.id} = {
          inherit (datasource) psk;
          inbound."grafana-${toString datasource.port}" = {
            proto = "tcp";
            inherit (datasource) port;
          };
        };
      })
      (lib.optionalAttrs gated (lib.mkIf selected {
        idr.${datasource.kind}.queryGateway = {
          id = datasource.queryGateway;
          clients."${mesh.id}-${name}" =
            {
              inherit (datasource) psk port;
              inherit (mesh) id;
              password = lib.mapNullable top.idr-lib.secretSourceOf datasource.password;
            }
            // lib.optionalAttrs tenanted {inherit (datasource) tenant;};
        };
      }))
    ];
  };
in {
  inherit kinds endpointId displaced;

  option = mkOption {
    type = types.attrsOf (types.submodule ({
      name,
      config,
      ...
    }: {
      options = {
        kind = mkOption {
          type = types.enum (lib.attrNames kinds);
          description = "Which backend the data source reads: its Grafana plugin, URL and the links to the other data sources.";
        };
        id = mkOption {
          type = types.strMatching "[0-9a-f]{12}";
          description = "Mesh ID of the backend's service.";
        };
        queryGateway = mkOption {
          type = types.nullOr (types.strMatching "[0-9a-f]{12}");
          default = null;
          example = "1a1a1a1a1a1b";
          description = ''
            Mesh ID of the query gateway that the backend starts when it
            imports this data source's module. On Mimir, Loki, Tempo and
            Pyroscope each port serves queries for one tenant. Alertmanager
            has no tenants and also allows creating and expiring silences.
            With null, Grafana connects directly to the backend's API.
          '';
        };
        password = mkOption {
          type = types.nullOr top.idr-lib.types.sharedSecret;
          default = null;
          example = lib.literalExpression ''
            {
              sopsFile = ./logs.enc.json;
              key = "query_password";
              generate.password = {};
            }
          '';
          description = ''
            Password for HTTP Basic authentication at the query gateway.
            All data sources sharing a port must use authentication or all
            must omit it. A generated password can rotate with two days of
            overlap. IDR binds the credential to its provisioned data source
            in organization 1. Required for every mesh data source when
            `provisioning.organizations` declares other organizations.
          '';
        };
        psk = mkOption {
          type = top.idr-lib.types.secretSource;
          description = "Source of the mesh PSK shared by Grafana and the query gateway, or the backend for direct access. Both machines read it.";
        };
        port = mkOption {
          type = types.port;
          default = kinds.${config.kind}.port;
          defaultText = lib.literalMD "by `kind`: ${lib.concatStringsSep ", " (lib.mapAttrsToList (kind: value: "${kind} ${toString value.port}") kinds)}";
          description = "Port Grafana queries on the gateway or, for direct access, on the backend's HTTP API.";
        };
        tenant = mkOption {
          type = types.str;
          default = "anonymous";
          example = "production";
          description = ''
            The tenant whose data the data source reads, sent in the header
            `X-Scope-OrgID`: the `tenant` of the collectors' sinks that write it.
          '';
        };
        settings = mkOption {
          type = types.attrsOf json;
          default = {};
          example = {
            isDefault = true;
            jsonData.maxLines = 5000;
          };
          description = ''
            The data source's entry in Grafana's provisioning format, over the
            one that idr makes of the options above: `uid` is the attribute's
            name, and the entry has the URL, the tenant's header and links to
            data sources of the other kinds, the first by name of each. A
            null value leaves a default value out, and `lib.mkForce null` a
            default object, such as the link `jsonData.tracesToMetrics`.
            Values are literal: idr writes a
            `$` so that Grafana keeps it. A secret reference can take the place
            of any string, such as one in `secureJsonData`; its value must not
            contain `$`, which Grafana would replace.
          '';
        };
        module = mkOption {
          type = types.deferredModule;
          readOnly = true;
          description = ''
            Module for the backend's service to import. It opens `port` on
            the query gateway to its Grafana peer, or for direct access opens
            the backend's own query port.
          '';
        };
      };
      config = {
        settings = defaults name config;
        module = backendModule name config;
      };
    }));
    default = {};
    description = "Grafana's data sources for the backends of the mesh, by their uid.";
  };
}
