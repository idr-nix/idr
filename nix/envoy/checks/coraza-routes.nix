# Ingress selectors see only the routes their application contributed.
# Egress selectors see the merged tables served by that caller's listeners.
{
  lib,
  meshMachine,
  owner,
  manager,
  failed,
}: let
  appId = "333333333333";
  gatewayId = "555555555555";
  egressId = "666666666666";
  route = name: path: {
    inherit name;
    match.path = path;
    direct_response.status = 200;
  };
  table = name: routes: {
    inherit name;
    virtual_hosts = [
      {
        name = "shared";
        inherit routes;
      }
    ];
  };
  ours = [
    (route "single-target" "/ours")
    (route "duplicated-target" "/left")
    (route "duplicated-target" "/right")
    # Identical exports at the same logical location can come from replicas.
    (route "identical-target" "/repeated")
    (route "identical-target" "/repeated")
  ];
  theirs = [(route "single-target" "/theirs") (route "neighbor-target" "/neighbor")];
  # A literal null still refers to a route and must resolve uniquely.
  overrides = lib.genAttrs ["single-target" "missing-target" "duplicated-target" "identical-target" "neighbor-target"] (_: null);
  apps =
    (meshMachine {
      app = {
        imports = [
          (owner appId {
            routes = "common";
            corazaRoutes = overrides;
            envoy.resources.routes = [(table "common" ours)];
          })
        ];
        idr.envoy.gateways.outbound = {
          id = egressId;
          psk.exec = "printf %s public-test-psk";
          egress.listeners = ["main" "alias"];
          egress.corazaRoutes = overrides;
          egress.envoy.resources.listeners = map (name: {
            inherit name;
            filter_chains = [{name = "shared";}];
          }) ["main" "alias"];
        };
      };
      neighbor = owner "444444444444" {
        routes = "common";
        envoy.resources.routes = [(table "common" theirs)];
      };
    }).system.services;
  listener = name: port: tableName: filterMatch: {
    inherit name;
    address.socket_address = {
      address = "::";
      port_value = port;
    };
    filter_chains = [
      {
        name = "shared";
        filter_chain_match = filterMatch;
        filters = [
          (lib.recursiveUpdate manager {
            typed_config = {
              rds.route_config_name = tableName;
              http_filters = [(lib.last manager.typed_config.http_filters)];
            };
          })
        ];
      }
    ];
  };
  gateways =
    (meshMachine {
      ingress = {
        imports = [apps.app.idr.envoy.gateways.public.module apps.neighbor.idr.envoy.gateways.public.module];
        idr.mesh.id = gatewayId;
        idr.envoy.httpRedirect.enable = false;
        idr.envoy.resources.listeners = [(listener "main" 8000 "common" {})];
      };
      egress = {
        imports = [apps.app.idr.envoy.gateways.outbound.module];
        idr.mesh.id = egressId;
        idr.envoy.resources = {
          # Two reachable listeners serve the same RDS table. A route in that
          # table counts once. A third, unselected table can reuse its name.
          listeners = [
            (listener "main" 8000 "common" {})
            (listener "alias" 8001 "common" {})
            (listener "other" 8002 "separate" {
              direct_source_prefix_ranges = [
                {
                  address_prefix = "fd00::";
                  prefix_len = 8;
                }
              ];
            })
          ];
          routes = [(table "common" ours) (table "separate" theirs)];
        };
      };
    }).system.services;
  reports = direction: name:
    lib.any (message: lib.hasInfix "idr.envoy.gateways.<name>.${direction}.corazaRoutes" message && lib.hasInfix appId message && lib.hasInfix name message)
    (failed gateways.${direction});
in
  lib.all (direction:
    lib.all (reports direction) ["missing-target" "duplicated-target" "neighbor-target"]
    && lib.all (name: !(reports direction name)) ["single-target" "identical-target"])
  ["ingress" "egress"]
