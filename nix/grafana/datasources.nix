# The data sources of idr.grafana: Grafana's entries for the backends, with
# the links between their signals, and the module that each backend imports.
{
  top,
  lib,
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
        url = mkDefault "http://${endpointId datasource}.mesh:${toString datasource.port}${kinds.${kind}.path}";
        jsonData.httpHeaderName1 = mkDefault "X-Scope-OrgID";
        secureJsonData.httpHeaderValue1 = mkDefault datasource.tenant;
      }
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
    supportsGateway = datasource.kind != "alertmanager";
  in {
    _file = "${path} of service ${unit}";
    imports =
      [top.self.modules.service.mesh]
      ++ lib.optional (gated && supportsGateway) (lib.modules.importApply ./query-gateway.nix {
        inherit top;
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
            assertion = !gated || (supportsGateway && own);
            message = "Grafana's ${path} sets queryGateway, which only the services of idr's Loki, Mimir, Tempo and Pyroscope modules provide.";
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
      (lib.optionalAttrs (gated && supportsGateway) (lib.mkIf selected {
        idr.${datasource.kind}.queryGateway = {
          id = datasource.queryGateway;
          clients."${mesh.id}-${name}" = {
            inherit (datasource) psk port tenant;
            inherit (mesh) id;
          };
        };
      }))
    ];
  };
in {
  inherit kinds endpointId;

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
            Mesh ID of the backend's read-only gateway for Mimir, Loki, Tempo
            or Pyroscope. The backend starts the gateway when it imports this
            data source's module. Grafana reaches only query endpoints for
            `tenant` on `port`. Data sources of the same backend share the
            gateway ID, and each tenant uses its own port. With null, Grafana
            connects directly to the backend's API.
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
