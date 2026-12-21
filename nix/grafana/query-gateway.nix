# The gateway of a store for Grafana's queries, which the modules of the data
# sources bring: an Envoy sub-service that passes only queries, with one tenant
# on each port.
{
  top,
  kind,
}: {
  config,
  options,
  lib,
  ...
}: let
  inherit (lib) mkOption types;
  store = config.idr.${kind};
  cfg = store.queryGateway;
  mesh = config.idr.mesh;
  tcp = port: {
    proto = "tcp";
    inherit port;
  };
  clients = lib.attrValues cfg.clients;
  byPort = lib.groupBy (client: toString client.port) clients;
  tenants = lib.mapAttrs (_: entries: lib.unique (map (client: client.tenant) entries)) byPort;
  ambiguous = lib.filterAttrs (_: names: lib.length names > 1) tenants;
  peers = lib.groupBy (client: client.id) clients;
  bypassing = lib.intersectLists (lib.attrNames peers) (lib.attrNames mesh.peers);

  exact = paths: map (path: {inherit path;}) paths;
  patterns = paths: map (regex: {safe_regex = {inherit regex;};}) paths;
  at = prefix: names: map (name: prefix + name) names;
  rules =
    {
      loki = let
        api = "/loki/api/v1/";
        query =
          exact (at api [
            "query"
            "query_range"
            "format_query"
            "labels"
            "label"
            "series"
            "index/stats"
            "index/volume"
            "index/volume_range"
            "patterns"
            "detected_fields"
            "detected_labels"
          ])
          ++ patterns ["${api}label/[^/]+/values" "${api}detected_field/[^/]+/values"];
      in {
        GET = query ++ exact ["/loki/api/v1/status/buildinfo" "/loki/api/v1/tail" "/ready"];
        POST = query;
      };
      mimir = let
        prefix = store.settings.api.prometheus_http_prefix or null;
        api = "${
          if prefix == null
          then "/prometheus"
          else prefix
        }/api/v1/";
        query = exact (at api [
          "query"
          "query_range"
          "query_exemplars"
          "series"
          "labels"
          "format_query"
          "cardinality/label_names"
          "cardinality/label_values"
          "cardinality/active_series"
          "cardinality/active_native_histogram_metrics"
        ]);
      in {
        GET = query ++ exact (at api ["metadata" "rules" "alerts" "status/buildinfo"]) ++ patterns ["${api}label/[^/]+/values"];
        POST = query ++ exact (at api ["read"]);
      };
      tempo = let
        prefix = store.settings.http_api_prefix or null;
        base =
          if prefix == null
          then ""
          else lib.removeSuffix "/" prefix;
      in {
        GET =
          exact (at base ["/api/echo" "/api/search" "/api/search/tags" "/api/v2/search/tags" "/api/metrics/query" "/api/metrics/query_range"])
          ++ patterns (at (lib.escapeRegex base) ["/api/(v2/)?traces/[0-9A-Fa-f]+" "/api/(v2/)?search/tag/[^/]+/values"]);
        POST = exact (["${base}/api/v2/traces/diff"]
          ++ at "/tempopb.StreamingQuerier/" [
            "Search"
            "SearchTags"
            "SearchTagsV2"
            "SearchTagValues"
            "SearchTagValuesV2"
            "MetricsQueryRange"
            "MetricsQueryInstant"
          ]);
      };
      pyroscope.POST = exact (at "/querier.v1.QuerierService/" [
        "LabelNames"
        "LabelValues"
        "ProfileTypes"
        "Series"
        "SelectSeries"
        "SelectMergeStacktraces"
        "SelectMergeProfile"
        "SelectHeatmap"
        "SelectMergeSpanProfile"
      ]);
    }.${
      kind
    };

  listenerName = port: "query-${port}";
  routes = port: names: let
    tenant = lib.head names;
  in {
    name = listenerName port;
    request_headers_to_add = [
      {
        header = {
          key = "X-Scope-OrgID";
          value = tenant;
        };
        append_action = "OVERWRITE_IF_EXISTS_OR_ADD";
      }
    ];
    virtual_hosts = [
      {
        name = "queries";
        domains = ["*"];
        routes = lib.concatLists (lib.mapAttrsToList (method: matches:
          map (path: {
            match =
              path
              // {
                headers = [
                  {
                    name = ":method";
                    string_match.exact = method;
                  }
                  # If deployments briefly disagree, fail the query rather than show another tenant.
                  {
                    name = "x-scope-orgid";
                    string_match.exact = tenant;
                  }
                ];
              };
            route = {
              cluster = "backend";
              timeout = "0s";
            };
          })
          matches)
        rules);
      }
    ];
  };
  multitenancy =
    if kind == "loki"
    then "auth_enabled"
    else "multitenancy_enabled";
in {
  # A store imports the modules of several data sources.
  key = "${toString ./query-gateway.nix}#${kind}";

  options.idr.${kind}.queryGateway = {
    id = mkOption {
      type = types.nullOr (types.strMatching "[0-9a-f]{12}");
      default = null;
      internal = true;
      description = "Mesh ID declared by the Grafana data sources that use the query gateway.";
    };
    clients = mkOption {
      type = types.attrsOf (types.submodule {
        options = {
          id = mkOption {
            type = types.str;
            description = "Mesh ID of Grafana.";
          };
          psk = mkOption {
            type = top.idr-lib.types.secretSource;
            description = "Source of the mesh PSK shared with Grafana.";
          };
          port = mkOption {
            type = types.port;
            description = "Listener port that Grafana queries.";
          };
          tenant = mkOption {
            type = types.strMatching "[A-Za-z0-9!._*'()-]{1,150}";
            description = "Tenant that the listener accepts.";
          };
        };
      });
      default = {};
      internal = true;
      description = "Grafana data sources that read this store through the query gateway.";
    };
  };

  # Another service than the store's module has none of its options.
  config = lib.optionalAttrs (options ? idr.${kind}.port) (lib.mkIf (cfg.id != null) {
    idr.${kind}.settings.${multitenancy} = lib.mkDefault true;
    assertions = [
      {
        assertion = store.settings.${multitenancy} == true;
        message = "idr.${kind}.settings.${multitenancy} must be enabled when using the query gateway.";
      }
      {
        assertion = cfg.id != mesh.id && cfg.id != store.gateway.id;
        message = "idr.${kind}.queryGateway.id must differ from the store's mesh ID and the ingest gateway's mesh ID.";
      }
      {
        assertion = ambiguous == {};
        message = "idr.${kind}.queryGateway accepts one tenant per port. Give each tenant its own Grafana data source port. Conflicting ports: ${lib.concatStringsSep ", " (lib.attrNames ambiguous)}.";
      }
      {
        assertion = bypassing == [];
        message = "The Grafana peers ${lib.concatStringsSep ", " bypassing} must reach idr.${kind} only through its query gateway.";
      }
    ];
    idr.mesh.peers.${cfg.id} = {
      link = true;
      inbound.query = tcp store.port;
    };
    services.query-gateway = {
      imports = [top.self.modules.service.envoy];
      idr.mesh = {
        inherit (cfg) id;
        inherit (mesh) etcd;
        peers = lib.mkMerge ([{${mesh.id}.link = true;}]
          ++ map (client: {
            ${client.id} = {
              inherit (client) psk;
              inbound."query-${toString client.port}" = tcp client.port;
            };
          })
          clients);
        healthChecks.backend.tcp = {
          host = "${mesh.id}.mesh";
          port = store.port;
        };
      };
      idr.envoy.resources = import ./gateway-resources.nix {inherit lib;} {
        routesByPort = lib.mapAttrs routes tenants;
        backendId = mesh.id;
        backendPort = store.port;
        websocket = kind == "loki";
        grpc = kind == "tempo";
      };
    };
  });
}
