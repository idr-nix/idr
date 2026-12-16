# Attach a single extProc to each protected HTTP route. A shared route can
# have both its own policy and a policy chosen by the connecting workload.
{
  lib,
  idr-lib,
  settings,
  callers,
  routes,
  endpoints,
  port,
  gateway,
}: let
  inherit (builtins) attrNames attrValues isAttrs isList isString toJSON;
  inherit (lib) optional optionalAttrs optionals;
  inherit (idr-lib) hashJSON resolveCorazaPolicy;
  list = value:
    if isList value
    then lib.filter isAttrs value
    else [];

  listeners = import ./listeners.nix {inherit lib;} settings;
  http = listeners.route "http";
  httpRoutes = list (settings.routes or []);
  features = lib.filter (name: listeners.feature name settings.${name} != []) listeners.features;
  named = route: isString (route.name or null);
  routePolicy = route:
    if named route
    then routes.${route.name} or null
    else null;

  # Resolve each caller's choice before combining it with the independent
  # policy of the gateway route. A missing key inherits its default while
  # an explicit null removes that caller from this attachment's group.
  clients = lib.filterAttrs (_: c: c.default != null || c.routes != {} || c.endpoints != {}) callers;
  group = choices: let
    policies = lib.filterAttrs (_: p: p != null) choices;
    members = lib.mapAttrs (_: hashJSON) policies;
  in {
    inherit policies members;
    revision = hashJSON members;
  };
  defaults = group (lib.mapAttrs (_: c: c.default) clients);
  overrides = field: let
    names = lib.unique (lib.concatMap (c: attrNames c.${field}) (attrValues clients));
  in
    lib.genAttrs names (name: group (lib.mapAttrs (_: c: c.${field}.${name} or c.default) clients));
  byRoute = overrides "routes";
  byEndpoint = overrides "endpoints";
  routeGroup = route:
    if named route
    then byRoute.${route.name} or defaults
    else defaults;
  endpointGroup = name: byEndpoint.${name} or defaults;

  protected = route: (routePolicy route != null || (routeGroup route).policies != {}) && http route != [];
  managed = lib.filter protected httpRoutes;
  # The gateway's own policy for every caller of a built-in endpoint.
  endpointPolicy = name: endpoints.${name} or null;
  managedFeatures = lib.filter (name: endpointPolicy name != null || (endpointGroup name).policies != {}) features;
  active = clients != {} || routes != {} || endpoints != {};

  # Agentgateway selects one conditional entry and accepts at most 64 per
  # policy. Group by the three transport choices, irrespective of the number
  # of clients or distinct SecLang configurations.
  transport = declared: let
    policies = map resolveCorazaPolicy declared;
  in {
    failureMode =
      if lib.any (p: p.failureMode != "open") policies
      then "failClosed"
      else "failOpen";
    processingOptions = let
      body = field: let
        inspecting = lib.filter (p: p.${field}) policies;
      in
        if lib.any (p: p."${field}LimitAction" != "ProcessPartial") inspecting
        then "buffered"
        else if inspecting != []
        then "bufferedPartial"
        else "none";
      requestBodyMode = body "requestBody";
    in {
      inherit requestBodyMode;
      requestHeaderMode = "send";
      responseHeaderMode = "send";
      responseBodyMode = body "responseBody";
      # Agentgateway forwards the original request trailers after its
      # buffered body when the processor acknowledges both messages.
      requestTrailerMode =
        if requestBodyMode == "buffered"
        then "send"
        else "skip";
      responseTrailerMode = "skip";
      allowModeOverride = false;
    };
  };
  inspection = static: selected: let
    routePolicies = optional (static != null) static;
    byTransport = builtins.groupBy (range: toJSON (transport (routePolicies ++ [selected.policies.${range}]))) (attrNames selected.policies);
    entry = withCaller: modes:
      modes
      // {
        host = "127.0.0.1:${toString port}";
        # This namespace opens the local gRPC stream with initial metadata.
        # Text constants are CEL string literals. The source is the direct
        # TCP peer, including when a gateway accepts PROXY protocol.
        metadataContext."agentgateway.dev.grpc_initial_metadata" =
          {
            idr-coraza-direction = toJSON "agentgateway";
            idr-coraza-service = toJSON gateway;
          }
          // optionalAttrs (static != null) {idr-coraza-policy = toJSON (hashJSON static);}
          // optionalAttrs withCaller {
            idr-coraza-callers = toJSON selected.revision;
            idr-coraza-source = "source.rawAddress";
          };
        requestAttributes = {
          "source.address" = "source.rawAddress";
          "source.port" = "source.rawPort";
          "destination.address" = "destination.address";
          "destination.port" = "destination.port";
          "request.protocol" = "request.version";
        };
      };
    fallback = entry false (transport routePolicies);
  in
    if selected.policies == {}
    then fallback
    else {
      conditional =
        lib.mapAttrsToList (modes: ranges:
          (entry true (builtins.fromJSON modes))
          // {condition = "${toJSON ranges}.exists(range, cidr(range).containsIP(source.rawAddress))";})
        byTransport
        ++ optional (static != null) fallback;
    };
  attach = section: static: selected: let
    existing = section.policies or null;
  in
    section
    // {
      policies =
        (
          if existing == null
          then {}
          else existing
        )
        // {extProc = inspection static selected;};
    };

  # A delegated child route can supply a more-specific extProc and displace
  # its parent's. Walk only the groups reachable through protected parents.
  groups = lib.listToAttrs (map (g: lib.nameValuePair g.name g) (lib.filter named (list (settings.routeGroups or []))));
  delegated = route:
    map (backend: {key = backend.routeGroup;})
    (lib.filter (backend: isString (backend.routeGroup or null) && groups ? ${backend.routeGroup}) (list (route.backends or [])));
  reachable = builtins.genericClosure {
    startSet = lib.concatMap delegated managed;
    operator = node: lib.concatMap delegated (list (groups.${node.key}.routes or []));
  };
  routePath = prefix: idx: r:
    if named r
    then "${prefix}.${r.name}"
    else "${prefix}[${toString idx}]";
  nativeExtProc = path: section: optional ((section.policies.extProc or null) != null) "${path}.policies.extProc";
  inlineConflicts =
    lib.concatLists (lib.imap0 (i: r: optionals (protected r) (nativeExtProc (routePath "routes" i r) r)) httpRoutes)
    ++ lib.concatMap (g:
      lib.concatLists (lib.imap0 (i: r: nativeExtProc (routePath "routeGroups.${g.key}.routes" i r) r)
        (list (groups.${g.key}.routes or []))))
    reachable
    ++ lib.concatMap (name: nativeExtProc name settings.${name}) managedFeatures;

  # The separate top-level policies list can target the same route or a
  # listener it inherits from. Agentgateway gives a delegated child's
  # extProc precedence over its parent. Conversely an inline extProc would
  # overwrite a native targeted policy on the parent. Diagnose both.
  nameOf = idx: r: {
    name =
      if named r
      then r.name
      else "route${toString idx}";
    namespace =
      if isString (r.namespace or null)
      then r.namespace
      else "default";
  };
  managedListeners = lib.unique (lib.concatMap http managed);
  routeNames =
    lib.concatMap (listener:
      lib.concatLists (lib.imap0 (idx: r: optional (protected r) (nameOf idx r))
        (lib.filter (r: lib.elem listener (http r)) httpRoutes)))
    managedListeners
    ++ lib.concatMap (g: lib.imap0 nameOf (list (groups.${g.key}.routes or []))) reachable;
  # A standalone LLM port applies llm.policies.extProc before routing.
  # All other application and feature route attachments run after routing.
  featureTargets = lib.concatMap (name:
    map (listener: {
      inherit listener;
      phase =
        if name == "llm" && listener.standalone
        then "gateway"
        else "route";
      route = {
        namespace = "internal";
        name =
          if name == "llm"
          then "llm:request"
          else "default";
      };
    }) (listeners.feature name settings.${name}))
  managedFeatures;
  conflictsWithTarget = p: let
    phase =
      if (p.phase or null) == "gateway"
      then "gateway"
      else "route";
    routesInPhase = optionals (phase == "route") routeNames ++ map (t: t.route) (lib.filter (t: t.phase == phase) featureTargets);
    listenersInPhase = optionals (phase == "route") managedListeners ++ map (t: t.listener) (lib.filter (t: t.phase == phase) featureTargets);
    rt = p.target.route or {};
    gw = p.target.gateway or {};
    # A local file uses the default/default gateway identity. Its concrete
    # listeners carry the gateway/listener reference used in routes. In
    # agentgateway 1.7, extProc lookup uses these names. Only frontend
    # policies look up a gateway target qualified by port.
    listenerMatches = l: (gw.listenerName or null) == null || gw.listenerName == l.reference;
    # Standalone route conversion sets both kind and rule name to None,
    # including when the input route declares a ruleName.
    routeMatches =
      phase
      == "route"
      && (rt.kind or null) == null
      && (rt.ruleName or null) == null
      && lib.any (r: r.name == (rt.name or null) && r.namespace == (rt.namespace or null)) routesInPhase;
    gatewayMatches =
      (gw.gatewayName or null)
      == "default"
      && (gw.gatewayNamespace or null) == "default"
      && (gw.port or null) == null
      && lib.any listenerMatches listenersInPhase;
  in
    (p.policy.extProc or null) != null && (routeMatches || gatewayMatches);
  targetedConflicts = lib.concatLists (lib.imap0 (idx: p: let
    location =
      if isString (p.name.name or null) && isString (p.name.namespace or null)
      then "policies.${p.name.namespace}/${p.name.name}"
      else "policies[${toString idx}]";
  in
    optional (conflictsWithTarget p) "${location}.policy.extProc targeting ${toJSON p.target}")
  (list (settings.policies or [])));
  conflictingPaths = inlineConflicts ++ targetedConflicts;
  namedRoutes = builtins.groupBy (r: r.name) (lib.filter named httpRoutes);
  missingRoutes = table:
    lib.filter (name: let
      matches = namedRoutes.${name} or [];
    in
      lib.length matches != 1 || http (lib.head matches) == []) (attrNames table);
  missing = missingRoutes routes;
  # Retain only tables and policies referenced by the rendered gateway.
  # An inherited default shared by many routes needs one registry entry.
  usedGroups =
    if clients == {}
    then {}
    else
      lib.listToAttrs (map (g: lib.nameValuePair g.revision g)
        (lib.filter (g: g.policies != {}) (map routeGroup managed ++ map endpointGroup managedFeatures)));
  missingEndpoints = lib.subtractLists features (attrNames endpoints);
  usedPolicies =
    lib.optionals (routes != {}) (lib.filter (p: p != null) (map routePolicy managed))
    ++ lib.filter (p: p != null) (map endpointPolicy managedFeatures)
    ++ lib.concatMap (g: attrValues g.policies) (attrValues usedGroups);
in {
  policies = lib.listToAttrs (map (p: lib.nameValuePair (hashJSON p) p) usedPolicies);
  callerGroups = lib.mapAttrs (_: g: g.members) usedGroups;
  settings =
    settings
    // optionalAttrs (active && isList (settings.routes or null)) {
      routes = map (route:
        if isAttrs route && protected route
        then attach route (routePolicy route) (routeGroup route)
        else route)
      settings.routes;
    }
    // lib.genAttrs managedFeatures (name: attach settings.${name} (endpointPolicy name) (endpointGroup name));
  assertions =
    [
      {
        assertion = clients == {} || lib.any (r: http r != []) httpRoutes || features != [];
        message = "idr.agentgateway.coraza needs an HTTP route, LLM or MCP endpoint on the selected gateway.";
      }
      {
        assertion = missing == [];
        message = "idr.agentgateway-server.coraza.routes entries ${lib.concatStringsSep ", " missing} must name an existing, unambiguous route attached to an HTTP or HTTPS listener.";
      }
      {
        assertion = missingEndpoints == [];
        message = "idr.agentgateway-server.coraza.endpoints entries ${lib.concatStringsSep ", " missingEndpoints} must name an LLM or MCP section with an HTTP or HTTPS listener.";
      }
      {
        assertion = !active || conflictingPaths == [];
        message = "idr.agentgateway-server.coraza conflicts with native extProc at ${lib.concatStringsSep ", " conflictingPaths}.";
      }
    ]
    ++ lib.concatLists (lib.mapAttrsToList (range: c: let
        unknownRoutes = missingRoutes c.routes;
        unknownFeatures = lib.subtractLists features (attrNames c.endpoints);
      in [
        {
          assertion = unknownRoutes == [];
          message = "idr.agentgateway.corazaRoutes entries ${lib.concatStringsSep ", " unknownRoutes} for caller ${range} must name an existing, unambiguous top-level HTTP route attached to an HTTP or HTTPS listener.";
        }
        {
          assertion = unknownFeatures == [];
          message = "idr.agentgateway.corazaEndpoints entries ${lib.concatStringsSep ", " unknownFeatures} for caller ${range} must name an LLM or MCP section with an HTTP or HTTPS listener.";
        }
      ])
      clients);
}
