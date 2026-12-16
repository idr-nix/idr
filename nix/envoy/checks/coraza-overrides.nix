# Exercise native per-filter settings on both placements of an HTTP route
# table. A neighboring listener may use a filter with the same instance name.
{
  lib,
  idr-lib,
}: let
  adapter = import ../coraza.nix {inherit lib idr-lib;};
  policy =
    (lib.evalModules {
      modules = [
        {
          options.policy = lib.mkOption {
            type = idr-lib.types.corazaPolicy;
            default = {};
          };
        }
      ];
    }).config.policy;
  allowed = inline: scope: filterName: listeners: let
    override = at:
      lib.optionalAttrs (at == scope) {
        typed_per_filter_config.${filterName} = {
          "@type" = "type.googleapis.com/envoy.config.route.v3.FilterConfig";
          disabled = true;
        };
      };
    table =
      {
        name = "apps";
        virtual_hosts = [
          ({
              name = "shared";
              domains = ["*"];
              routes = [
                ({
                    match.prefix = "/";
                    route.weighted_clusters.clusters = [
                      ({
                          name = "app";
                          weight = 1;
                        }
                        // override "cluster")
                    ];
                  }
                  // override "route")
              ];
            }
            // override "host")
        ];
      }
      // override "table";
    manager =
      {
        "@type" = "type.googleapis.com/envoy.extensions.filters.network.http_connection_manager.v3.HttpConnectionManager";
        stat_prefix = "apps";
        http_filters = [{name = "envoy.filters.http.router";}];
      }
      // (
        if inline
        then {route_config = table;}
        else {rds.route_config_name = table.name;}
      );
    listener = name: config: {
      inherit name;
      filter_chains = [{filters = [{typed_config = config;}];}];
    };
    rendered = adapter.render {
      port = 1023;
      service = "egress";
      attachments = {
        applications = {};
        routes = {};
      };
      canReach = _: _: _: true;
      callers = [
        {
          inherit listeners policy;
          service = "caller";
          range = {
            address_prefix = "fd00::";
            prefix_len = 96;
          };
        }
      ];
      resources = {
        routes = lib.optional (!inline) table;
        clusters = [];
        listeners = [
          (listener "http" manager)
          (listener "other" (builtins.removeAttrs manager ["rds"]
            // {
              route_config = {
                name = "other";
                virtual_hosts = [];
              };
            }))
        ];
      };
    };
  in
    (builtins.tryEval (builtins.deepSeq rendered.resources true)).success && lib.all (check: check.assertion) rendered.assertions;
in
  lib.all (inline:
    lib.all (scope: !(allowed inline scope "idr.coraza.egress" ["http"])) ["table" "host" "route" "cluster"]
    && !(allowed inline "route" "idr.coraza.egress.processor" ["http"])
    && allowed inline "cluster" "another-filter" ["http"]
    && allowed inline "route" "idr.coraza.egress" ["other"]) [false true]
