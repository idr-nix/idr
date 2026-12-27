# Attach Coraza to the routes an ingress application contributed and to the
# direct source ranges of applications using an egress.
{
  lib,
  idr-lib,
}: let
  inherit (lib) concatMap mapAttrsToList optional optionalAttrs;
  inherit (idr-lib) hashJSON resolveCorazaPolicy;
  typed = name: {"@type" = "type.googleapis.com/${name}";};
  extension = name: type: config: {
    inherit name;
    typed_config = typed type // config;
  };
  httpManager = filter:
    (filter.typed_config."@type" or null) == "type.googleapis.com/envoy.extensions.filters.network.http_connection_manager.v3.HttpConnectionManager";
  # A shared RDS table is one attachment, even when HTTPS and HTTP/3 use it.
  # An inline route table belongs to its connection manager.
  rds = name: ["rds" name];
  inline = listener: chain: manager: ["inline" (listener.name or "") (chain.name or "") (manager.stat_prefix or "")];
  managers = listeners:
    concatMap (listener:
      concatMap (chain:
        map (filter: {
          inherit listener chain;
          manager = filter.typed_config;
        }) (lib.filter httpManager (chain.filters or [])))
      ((listener.filter_chains or []) ++ optional ((listener.default_filter_chain or null) != null) listener.default_filter_chain))
    listeners;
  inlineTable = listener: chain: manager: {
    location = inline listener chain manager;
    table = manager.route_config;
  };
  tables = resources:
    map (table: {
      location = rds table.name;
      inherit table;
    }) (resources.routes or [])
    ++ concatMap ({
      listener,
      chain,
      manager,
    }:
      optional (manager ? route_config) (inlineTable listener chain manager))
    (managers (resources.listeners or []));
  # Routes have no required name. Their lists concatenate during module merging.
  # Look up the intact route at the same location in the merged configuration.
  routeKey = location: host: path: route: builtins.toJSON [location host path (hashJSON route)];
  # The other native virtual-host routing form is a matcher tree whose
  # actions contain a Route or RouteList. The same traversal inventories
  # application contributions and rewrites the matching actions after merge.
  matcherRoutes = visit: let
    walk = path: value: let
      action = value.action.typed_config or {};
      kind = action."@type" or null;
      branch = path ++ [value.action.name or ""];
      # Native matcher lists concatenate when applications share a virtual
      # host. A predicate identifies its branch across that merge.
      nested =
        if lib.isList value
        then map (child: walk (path ++ optional (child ? predicate) (hashJSON child.predicate)) child) value
        else lib.mapAttrs (field: walk (path ++ [field])) value;
      results =
        if lib.isList nested
        then nested
        else lib.attrValues nested;
    in
      if kind == "type.googleapis.com/envoy.config.route.v3.Route" || kind == "type.googleapis.com/envoy.config.route.v3.RouteList"
      then let
        single = kind == "type.googleapis.com/envoy.config.route.v3.Route";
        routes = map (visit branch) (
          if single
          then [action]
          else action.routes or []
        );
      in {
        inherit routes;
        value =
          value
          // {
            action =
              value.action
              // {
                typed_config =
                  if single
                  then lib.head routes
                  else action // {inherit routes;};
              };
          };
      }
      else if lib.isList value || lib.isAttrs value
      then {
        routes = concatMap (child: child.routes) results;
        value =
          if lib.isList nested
          then map (child: child.value) nested
          else lib.mapAttrs (_: child: child.value) nested;
      }
      else {
        inherit value;
        routes = [];
      };
  in
    walk [];
  # Protobuf JSON also takes an integer as a string.
  bytes = value:
    if lib.isString value
    then lib.toIntBase10 value
    else value;
  # A stream over HTTP/1.1 buffers each body, a response's too, up to its
  # listener's per_connection_buffer_limit_bytes, or up to the first of these
  # limits that is set where that is larger. HTTP/2 and HTTP/3 streams buffer
  # up to their stream window instead.
  routeBuffer = host: route:
    bytes (lib.findFirst (limit: limit != null) 0 [
      (route.request_body_buffer_limit or null)
      (host.request_body_buffer_limit or null)
      (route.per_request_buffer_limit_bytes or null)
      (host.per_request_buffer_limit_bytes or null)
    ]);
  visitHost = visit: host: let
    routes = map (visit []) (host.routes or []);
    matched = matcherRoutes visit (host.matcher or {});
  in {
    all = routes ++ matched.routes;
    value = host // optionalAttrs (host ? routes) {inherit routes;} // optionalAttrs (host ? matcher) {matcher = matched.value;};
  };
  entries = resources:
    concatMap ({
      location,
      table,
    }:
      concatMap (host:
        (visitHost (path: route: {
            key = routeKey location host.name path route;
            name = builtins.toJSON [(table.name or "") host.name (route.name or "")];
            routeName =
              if lib.isString (route.name or null)
              then route.name
              else "";
            buffer = routeBuffer host route;
            inherit location;
          })
          host).all)
      (table.virtual_hosts or []))
    (tables resources);
  ingressFilter = upgrade:
    if upgrade
    then "idr.coraza.ingress.upgrade"
    else "idr.coraza.ingress";
  egressFilter = "idr.coraza.egress";
  egressProcessor = "${egressFilter}.processor";
  clusterName = "idr-coraza";
  processorType = "envoy.extensions.filters.http.ext_proc.v3.";
  grpc = {envoy_grpc.cluster_name = clusterName;};
  processing = declared: upgrade: let
    policy = resolveCorazaPolicy declared;
    body = field:
      if !policy.${field} || upgrade
      then "NONE"
      else if policy."${field}LimitAction" == "ProcessPartial"
      then "BUFFERED_PARTIAL"
      else "BUFFERED";
  in {
    failure_mode_allow = policy.failureMode == "open";
    processing_mode = {
      request_header_mode = "SEND";
      response_header_mode = "SEND";
      request_body_mode = body "requestBody";
      response_body_mode = body "responseBody";
      request_trailer_mode = "SEND";
      response_trailer_mode = "SEND";
    };
  };
  metadata = port: direction: attachment: upgrade:
    mapAttrsToList (key: value: {inherit key value;}) ({
        # Where the cluster connects to.
        x-envoy-original-dst-host = "127.0.0.1:${toString port}";
        idr-coraza-policy = hashJSON attachment.policy;
        idr-coraza-direction = direction;
        idr-coraza-service = attachment.service;
      }
      // optionalAttrs upgrade {idr-coraza-upgrade = "true";});
  # A processor inspects data and sends verdicts. Keep Content-Length intact
  # when Envoy passes an inspected body on unchanged.
  processor = name: config:
    extension name "${processorType}ExternalProcessor" ({
        grpc_service = grpc;
        allow_content_length_header = true;
        message_timeout = "5s";
        request_attributes = ["request.protocol" "source.address" "source.port" "destination.address" "destination.port"];
        response_attributes = ["request.protocol"];
      }
      // config);
  ingress = upgrade:
    processor (ingressFilter upgrade) {
      # Keep the filter in the chain so it sees the final route, including
      # rewrites by earlier filters. An unselected route sends no messages.
      processing_mode = {
        request_header_mode = "SKIP";
        response_header_mode = "SKIP";
        request_trailer_mode = "SKIP";
        response_trailer_mode = "SKIP";
        request_body_mode = "NONE";
        response_body_mode = "NONE";
      };
    };
  # Send no RPC for an unselected caller, even when its neighbor shares the
  # same route, HTTP connection manager, and upstream. Match the authenticated
  # mesh source at the socket, which clients cannot set with an HTTP header.
  egressMatcher = port: callers: upgrade:
    optionalAttrs (callers != []) {
      matcher_tree = {
        input = extension "source" "envoy.extensions.matching.common_inputs.network.v3.DirectSourceIPInput" {};
        custom_match = extension "ranges" "xds.type.matcher.v3.IPMatcher" {
          range_matchers =
            map (caller: {
              ranges = [caller.range];
              on_match.action = extension caller.service "envoy.extensions.filters.http.composite.v3.ExecuteFilterAction" {
                typed_config = processor egressProcessor (processing caller.policy upgrade
                  // {
                    grpc_service = grpc // {initial_metadata = metadata port "egress" caller upgrade;};
                  });
              };
            })
            callers;
        };
      };
    };
  # One RDS table can be served by listeners with different callers and by
  # both ordinary and upgrade filter chains. Each override addresses only
  # the instance for which its caller map and processing modes were built.
  egressName = scope: upgrade: "${egressFilter}.${builtins.hashString "sha256" scope.name}.${
    if upgrade
    then "upgrade"
    else "http"
  }";
  compositeType = "envoy.extensions.filters.http.composite.v3.";
  egress = port: name: callers: upgrade:
    extension name "${compositeType}Composite" {
      matcher = egressMatcher port (lib.filter (caller: caller.policy != null) callers) upgrade;
    };
in {
  inherit entries;
  # External route discovery can supply paths after Nix evaluation. Reject
  # such a contribution even if it also contains an inspectable static path.
  localRoutes = resources:
    lib.all ({manager, ...}: !(manager ? scoped_routes || manager ? scopedRoutes || manager ? rds.config_source))
    (managers (resources.listeners or []))
    && lib.all ({table, ...}: (table.vhds or null) == null) (tables resources);

  render = {
    resources,
    attachments,
    callers,
    forwardProxyListeners ? [],
    canReach,
    staticClusters ? [],
    port,
    service,
  }: let
    # Gateway-owned bindings use the explicit route name, independently of
    # any application's gateway module.
    explicit = lib.concatLists (mapAttrsToList (table: hosts:
      lib.concatLists (mapAttrsToList (host: routes:
        mapAttrsToList (route: policy: {
          name = builtins.toJSON [table host route];
          inherit policy;
          service = "${service}/${table}/${host}/${route}";
        })
        routes)
      hosts))
    attachments.routes);
    applications = lib.filterAttrs (_: app: app.policy != null || (app.corazaRoutes or {}) != {}) attachments.applications;
    active = applications != {} || explicit != [] || callers != [];
    actual = entries resources;
    byKey = lib.groupBy (route: route.key) actual;
    byName = lib.groupBy (route: route.name) actual;
    # A bare name identifies a route only within this application's effective
    # attachment. Identical route entries exported by replicas share a key.
    resolve = direction: service: overrides: available: let
      byRouteName = lib.groupBy (route: route.routeName) available;
      picks =
        mapAttrsToList (name: policy: let
          keys = lib.unique (map (route: route.key) (byRouteName.${name} or []));
        in {
          inherit name policy;
          key =
            if name != "" && lib.length keys == 1
            then lib.head keys
            else null;
        })
        overrides;
    in {
      policies = lib.listToAttrs (map (pick: lib.nameValuePair pick.key pick.policy) (lib.filter (pick: pick.key != null) picks));
      assertions =
        map (pick: {
          assertion = pick.key != null;
          message = "idr.envoy.gateways.<name>.${direction}.corazaRoutes of service ${service} needs exactly one reachable HTTP route named '${pick.name}' in that application's ${direction} attachment.";
        })
        picks;
    };
    ingressPicks = lib.mapAttrs (service: app:
      resolve "ingress" service (app.corazaRoutes or {})
      (lib.filter (route: lib.elem route.location reachable) (concatMap (key: byKey.${key} or []) app.routes)))
    applications;
    owned = lib.groupBy (entry: entry.key) (lib.concatLists (mapAttrsToList (service: app:
      concatMap (key: let
        policy = ingressPicks.${service}.policies.${key} or app.policy;
      in
        optional (policy != null) {inherit key service policy;})
      app.routes)
    applications));
    binding = lib.listToAttrs (map (item: lib.nameValuePair item.name item) explicit);
    claims = route:
      (owned.${route.key} or []) ++ optional (binding ? ${route.name}) binding.${route.name};
    selected = lib.filter (route: claims route != []) actual;
    selectors = lib.listToAttrs (map (route: lib.nameValuePair route.key (lib.head (claims route))) selected);
    selectedTables = lib.unique (map (route: route.location) selected);
    # Discover only RDS tables that IDR serves itself.
    locationOf = listener: chain: manager:
      if manager ? route_config
      then inline listener chain manager
      else if manager ? rds.route_config_name && (manager.rds.config_source or null) == null
      then rds manager.rds.route_config_name
      else null;
    http = managers resources.listeners;
    managerLocation = {
      listener,
      chain,
      manager,
    }:
      locationOf listener chain manager;
    reachable = map managerLocation http;
    usesListener = listener: caller: lib.elem listener.name caller.listeners;
    forCaller = caller: lib.filter (item: usesListener item.listener caller && canReach item.listener item.chain caller.range) http;
    egressPicks = map (caller: let
      locations = lib.unique (map managerLocation (forCaller caller));
      picks = resolve "egress" caller.service (caller.corazaRoutes or {}) (lib.filter (route: lib.elem route.location locations) actual);
    in
      caller
      // {
        inherit (picks) assertions;
        overrides = picks.policies;
      })
    callers;
    # An internal listener's connections have no mesh source to match, but
    # each is of the one caller that the listener is bound to.
    boundBy = lib.listToAttrs (concatMap (caller:
      lib.optionals (caller.policy != null)
      (map (listener: lib.nameValuePair listener caller) (caller.boundListeners or [])))
    callers);
    hasPolicy = caller: caller.policy != null || lib.any (policy: policy != null) (lib.attrValues caller.overrides);
    activeCallers = lib.filter hasPolicy egressPicks;
    # Scope the HCM matcher to its listener's callers even where two
    # listeners reference the very same route table.
    scopes = lib.filterAttrs (_: scope: scope.early != [] || scope.routed != []) (lib.genAttrs
      (lib.unique (concatMap (caller: caller.listeners) activeCallers))
      (name: let
        locations = map managerLocation (lib.filter (item: item.listener.name == name) http);
        here = key: _: lib.any (route: lib.elem route.location locations) byKey.${key};
        serving =
          lib.filter hasPolicy (map (caller: caller // {overrides = lib.filterAttrs here caller.overrides;})
            (lib.filter (caller: lib.elem name caller.listeners) activeCallers));
        groups = builtins.partition (caller: caller.overrides == {}) serving;
      in {
        inherit name;
        early = groups.right;
        routed = groups.wrong;
      }));
    byLocation =
      lib.groupBy (item: builtins.toJSON (managerLocation item))
      (lib.filter (item: scopes ? ${item.listener.name}) http);
    scopesAt = location:
      map (name: scopes.${name}) (lib.unique (map (item: item.listener.name)
          (byLocation.${builtins.toJSON location} or [])));
    assertions =
      mapAttrsToList (id: app: {
        assertion =
          app.local
          && lib.any (key: byKey ? ${key}) app.routes
          && (app.policy == null || lib.all (key: !(byKey ? ${key})) app.ambiguous);
        message = "idr.envoy.gateways.<name>.ingress.coraza of service ${id} needs uniquely owned HTTP routes after merging. An identical route supplied by another application or the gateway needs an explicit gateway route policy.";
      })
      applications
      ++ concatMap (pick: pick.assertions) (lib.attrValues ingressPicks)
      ++ concatMap (caller: caller.assertions) egressPicks
      ++ map (item: {
        assertion = lib.length (byName.${item.name} or []) == 1;
        message = "idr.envoy.coraza.routes requires a unique named HTTP route for ${item.service}.";
      })
      explicit
      ++ map (route: {
        assertion =
          lib.elem route.location reachable
          && lib.length (owned.${route.key} or []) <= 1
          && lib.all (claim: claim.policy == selectors.${route.key}.policy) (claims route);
        message = "Coraza attachments to Envoy route ${route.name} must agree on the policy, identify a single application, and reach an HTTP connection manager.";
      })
      selected
      ++ map (route: let
        policy = selectors.${route.key}.policy;
        limits = map (field: policy."${field}Limit") (lib.filter (field: policy.${field} && (policy."${field}Limit" or null) != null) ["requestBody" "responseBody"]);
        # Envoy's default per_connection_buffer_limit_bytes is 1 MiB.
        buffer = item: lib.max route.buffer (bytes (item.listener.per_connection_buffer_limit_bytes or 1048576));
        http1 = item: lib.elem (item.manager.codec_type or item.manager.codecType or "AUTO") ["AUTO" "HTTP1"];
        short = lib.optionals (limits != []) (lib.unique (map (item: item.listener.name or "") (lib.filter (item: http1 item && managerLocation item == route.location && lib.any (limit: limit > buffer item) limits) http)));
      in {
        assertion = short == [];
        message = "The Coraza policy of Envoy route ${route.name} inspects a body larger than the HTTP/1.1 buffer of listener ${lib.concatStringsSep ", " short}. Raise the route's request_body_buffer_limit or the listener's per_connection_buffer_limit_bytes to at least the policy's body limit.";
      })
      selected
      ++ map (caller: {
        assertion = forCaller caller != [];
        message = "idr.envoy.gateways.<name>.egress.coraza of service ${caller.service} needs an HTTP connection manager reachable from that service on a selected egress listener.";
      })
      callers
      ++ [
        {
          assertion = policies == [] || !(lib.any (cluster: (cluster.name or null) == clusterName) (resources.clusters ++ staticClusters));
          message = "Envoy's Coraza processor uses cluster ${clusterName}; choose another name for the existing cluster.";
        }
      ];
    # Upgrade chains get their own filter name. Their per-route overrides
    # inspect the handshake while passing the upgraded byte stream through.
    perRoute = attachment: upgrade: {
      ${ingressFilter upgrade} =
        typed "${processorType}ExtProcPerRoute"
        // {
          overrides =
            processing attachment.policy upgrade
            // {
              grpc_initial_metadata = metadata port "ingress" attachment upgrade;
            };
        };
    };
    # Replace the entire matcher for this route. Callers without an override
    # keep their default, while a caller's explicit null removes its action.
    egressPerRoute = scope: key: let
      callers = concatMap (caller: let
        policy = caller.overrides.${key} or caller.policy;
      in
        optional (policy != null) (caller // {inherit policy;}))
      scope.routed;
    in
      lib.optionals (lib.any (caller: caller.overrides ? ${key}) scope.routed)
      (map (upgrade:
        lib.nameValuePair (egressName scope upgrade)
        (typed "${compositeType}CompositePerRoute" // {matcher = egressMatcher port callers upgrade;})) [false true]);
    filterSettings = value: value.typed_per_filter_config or value.typedPerFilterConfig or {};
    weightedClusters = route: route.route.weighted_clusters.clusters or route.route.weightedClusters.clusters or [];
    reservedConfig = names: value: lib.any (name: (filterSettings value) ? ${name}) names;
    protectRoute = reserved: listenerScopes: location: host: path: route: let
      key = routeKey location host.name path route;
      field =
        if route ? typedPerFilterConfig
        then "typedPerFilterConfig"
        else "typed_per_filter_config";
      previous = route.${field} or {};
      generated =
        optionalAttrs (selectors ? ${key}) (perRoute selectors.${key} false // perRoute selectors.${key} true)
        // lib.listToAttrs (concatMap (scope: egressPerRoute scope key) listenerScopes);
    in
      if reserved route || lib.any reserved (weightedClusters route)
      then throw "idr.envoy.coraza: route ${route.name or host.name} already configures the Coraza HTTP filter."
      else if generated == {}
      then route
      else route // {${field} = previous // generated;};
    protectTable = location: table: let
      # An override on any of these scopes can disable or reconfigure a
      # generated HTTP filter, including on a table used only for egress.
      listenerScopes = scopesAt location;
      names =
        lib.optionals (lib.elem location selectedTables) [(ingressFilter false) (ingressFilter true)]
        ++ lib.optionals (listenerScopes != []) [egressFilter egressProcessor]
        ++ concatMap (scope: lib.optionals (scope.routed != []) [(egressName scope false) (egressName scope true)]) listenerScopes;
      reserved = reservedConfig names;
    in
      if names == []
      then table
      else if reserved table || lib.any reserved (table.virtual_hosts or [])
      then throw "idr.envoy.coraza: route table ${table.name or ""} already configures the Coraza HTTP filter."
      else
        table
        // optionalAttrs (table ? virtual_hosts) {
          virtual_hosts = map (host: (visitHost (protectRoute reserved listenerScopes location host) host).value) table.virtual_hosts;
        };
    # Routes can enable an upgrade even when its connection manager provides
    # no default for that type. Give these types a headers-only filter chain,
    # keeping them disabled by default on other routes.
    routeUpgrades = table:
      lib.unique (concatMap (host:
        concatMap (route:
          map (item: item.upgrade_type or item.upgradeType)
          (route.route.upgrade_configs or route.route.upgradeConfigs or []))
        (visitHost (_: route: route) host).all)
      (table.virtual_hosts or []));
    # Only substitutions in outbound request values expose a formatter's
    # generic secret. The same formatter is also valid on response headers.
    requestSecret = mutations: let
      secret = value: lib.isString value && lib.hasInfix "%SECRET(" value;
      # Protobuf JSON also accepts null for an absent repeated field.
      listed = name: camel: let
        value = mutations.${name} or mutations.${camel} or null;
      in
        if value == null
        then []
        else value;
      headers =
        listed "request_mutations" "requestMutations"
        ++ listed "request_trailers_mutations" "requestTrailersMutations";
      query = listed "query_parameter_mutations" "queryParameterMutations";
    in
      lib.any (item: secret (item.append.header.value or null)) headers
      || lib.any (item: secret (item.append.record.value or null)) query;
    # Per-filter configuration on a route table, virtual host, route or
    # weighted cluster can introduce a secret for this filter instance.
    secretHeaderFilter = table: filter: let
      native = filter.typed_config or {};
      perRoute = layer: let
        entry = (filterSettings layer).${filter.name or ""} or {};
        config = entry.config or entry; # Envoy's optional FilterConfig wrapper.
      in
        (entry.disabled or false) != true && requestSecret (config.mutations or {});
    in
      ((native."@type" or null)
        == "type.googleapis.com/envoy.extensions.filters.http.header_mutation.v3.HeaderMutation"
        || (filter.name or null) == "envoy.filters.http.header_mutation")
      && (requestSecret (native.mutations or {})
        || perRoute table
        || lib.any (host:
          perRoute host
          || lib.any (route: perRoute route || lib.any perRoute (weightedClusters route))
          (visitHost (_: route: route) host).all) (table.virtual_hosts or []));
    rdsTables = lib.listToAttrs (map (table: lib.nameValuePair table.name table) resources.routes);
    protectManager = listener: chain: filter: let
      manager = filter.typed_config;
      table = manager.route_config or (rdsTables.${manager.rds.route_config_name or ""} or {});
      location = locationOf listener chain manager;
      inspectIngress = lib.elem location selectedTables;
      # Every HTTP chain on a selected listener checks the socket's actual
      # source address. Static reachability is only an attachment diagnostic.
      scope = scopes.${listener.name} or null;
      bound = boundBy.${listener.name or ""} or null;
      # The forward proxy's destination policy handles CONNECT handshakes.
      add = upgrade: tunnel: filters: let
        reserved =
          optional inspectIngress (ingressFilter upgrade)
          ++ optional (scope != null || bound != null) egressFilter
          ++ optional (scope != null && scope.routed != []) (egressName scope upgrade);
        credential = item:
          (item.name or null)
          == "envoy.filters.http.credential_injector"
          || (item.typed_config."@type" or null) == "type.googleapis.com/envoy.extensions.filters.http.credential_injector.v3.CredentialInjector"
          || secretHeaderFilter table item;
        # For route overrides, see native rewrites up to the first credential
        # injector or terminal filter. Default-only egress keeps its original
        # position before all native filters.
        before = lib.lists.findFirstIndex credential (lib.length filters - 1) filters;
        ingressIndex =
          lib.lists.findFirstIndex
          (item: lib.elem (item.name or null) (attachments.ingressBefore or []))
          (lib.length outbound - 1)
          outbound;
        # The two matchers have disjoint source ranges. A neighbor adding
        # route overrides never moves a default-only caller past a mutation.
        outbound =
          if tunnel
          then filters
          else if bound != null
          then
            [
              (processor egressFilter (processing bound.policy upgrade
                // {
                  grpc_service = grpc // {initial_metadata = metadata port "egress" bound upgrade;};
                }))
            ]
            ++ filters
          else if scope == null
          then filters
          else
            optional (scope.early != []) (egress port egressFilter scope.early upgrade)
            ++ (
              if scope.routed == []
              then filters
              else lib.take before filters ++ [(egress port (egressName scope upgrade) scope.routed upgrade)] ++ lib.drop before filters
            );
      in
        if filters == []
        then throw "idr.envoy.coraza: the inspected connection manager on listener ${listener.name} needs an HTTP filter chain."
        else if lib.any (item: lib.elem (item.name or null) reserved) filters
        then throw "idr.envoy.coraza: listener ${listener.name} already defines a generated Coraza HTTP filter."
        else if inspectIngress
        then lib.take ingressIndex outbound ++ [(ingress upgrade)] ++ lib.drop ingressIndex outbound
        else outbound;
      native =
        if manager ? httpFilters
        then "httpFilters"
        else "http_filters";
      filters = manager.${native} or [];
      upgradeField =
        if manager ? upgradeConfigs
        then "upgradeConfigs"
        else "upgrade_configs";
      defined = manager.${upgradeField} or [];
      missing =
        lib.subtractLists (map (item: lib.toLower (item.upgrade_type or item.upgradeType)) defined)
        (map lib.toLower (routeUpgrades table));
      upgrades =
        defined
        ++ map (upgrade_type: {
          inherit upgrade_type;
          enabled = false;
        })
        missing;
      proxyListener = lib.elem listener.name forwardProxyListeners;
    in
      if !inspectIngress && scope == null && bound == null
      then filter
      else
        filter
        // {
          typed_config =
            manager
            // {
              ${native} = add false false filters;
            }
            // optionalAttrs (manager ? route_config) {
              route_config = protectTable location manager.route_config;
            }
            // optionalAttrs (upgrades != []) {
              ${upgradeField} = map (item:
                item
                // {
                  filters = add true (proxyListener && lib.toLower (item.upgrade_type or item.upgradeType) == "connect") (
                    if (item.filters or []) == []
                    then filters
                    else item.filters
                  );
                })
              upgrades;
            };
        };
    protectChain = listener: chain:
      chain
      // optionalAttrs (chain ? filters) {
        filters = map (filter:
          if httpManager filter
          then protectManager listener chain filter
          else filter)
        chain.filters;
      };
    protectListener = listener:
      listener
      // optionalAttrs (listener ? filter_chains) {
        filter_chains = map (protectChain listener) listener.filter_chains;
      }
      // optionalAttrs ((listener.default_filter_chain or null) != null) {
        default_filter_chain = protectChain listener listener.default_filter_chain;
      };
    policies =
      map (route: selectors.${route.key}.policy) selected
      ++ concatMap (caller: lib.filter (policy: policy != null) ([caller.policy] ++ lib.attrValues caller.overrides)) activeCallers;
  in
    if !active
    then {
      inherit resources;
      assertions = [];
      policies = {};
    }
    else {
      inherit assertions;
      policies = lib.listToAttrs (map (policy: lib.nameValuePair (hashJSON policy) policy) policies);
      resources =
        resources
        // optionalAttrs (policies != []) {
          routes = map (table: protectTable (rds table.name) table) resources.routes;
          listeners = map protectListener resources.listeners;
          clusters =
            resources.clusters
            ++ [
              {
                name = clusterName;
                # Each call names its address. Envoy cuts the calls in progress
                # when it replaces a cluster, as it would for a new port here.
                type = "ORIGINAL_DST";
                lb_policy = "CLUSTER_PROVIDED";
                original_dst_lb_config.use_http_header = true;
                # The calls for all inspected routes share this cluster, in the
                # default priority. Envoy's own limit of 1024 would let one slow
                # application take the processor from all others.
                circuit_breakers.thresholds = [(lib.genAttrs ["max_connections" "max_pending_requests" "max_requests"] (_: 4294967295))];
                typed_extension_protocol_options."envoy.extensions.upstreams.http.v3.HttpProtocolOptions" =
                  typed "envoy.extensions.upstreams.http.v3.HttpProtocolOptions"
                  // {
                    explicit_http_config.http2_protocol_options = {};
                  };
              }
            ];
        };
    };
}
