# Resolve standalone agentgateway's gateway/listener references. The mesh
# opens the resulting ports to clients and Coraza uses the same HTTP paths.
{lib}: server: let
  objects = values:
    if lib.isList values
    then lib.filter lib.isAttrs values
    else [];
  gateways =
    if lib.isAttrs (server.gateways or null)
    then lib.filterAttrs (_: lib.isAttrs) server.gateways
    else {};
  listeners = lib.concatLists (lib.mapAttrsToList (name: cfg: let
    named = objects (cfg.listeners or []);
    listener = reference: item: {
      gateway = name;
      inherit reference;
      port = cfg.port or null;
      kind =
        if lib.elem (item.protocol or null) ["TCP" "TLS"]
        then "tcp"
        else "http";
      standalone = false;
    };
  in
    if named == []
    then [(listener name cfg)]
    else
      lib.imap0 (i: item: let
        listenerName =
          if lib.isString (item.name or null)
          then item.name
          else "listener${toString i}";
      in
        listener "${name}/${listenerName}" item)
      named)
  gateways);
  refs = section: lib.filter lib.isString (lib.toList (section.gateways or []));
  resolve = kind: names:
    lib.unique (lib.concatMap (name: lib.filter (l: l.kind == kind && lib.isInt l.port && (l.reference == name || l.gateway == name)) listeners) names);
  default = kind: resolve kind ["default"];
  route = kind: section:
    if refs section == []
    then default kind
    else resolve kind (refs section);
  # LLM and MCP can also create their own listener, including when neither
  # an explicit gateway nor a suitable default gateway was configured.
  feature = name: section:
    if refs section != []
    then resolve "http" (refs section)
    else if (section.port or null) == null && (name != "llm" || (section.tls or null) == null) && default "http" != []
    then default "http"
    else [
      {
        reference = name;
        kind = "http";
        port =
          if lib.isInt (section.port or null)
          then section.port
          else if name == "llm"
          then 4000
          else 3000;
        standalone = true;
      }
    ];
  features = lib.filter (name: lib.isAttrs (server.${name} or null)) ["llm" "mcp"];
in {
  inherit route feature features;
  ports = lib.unique (map (l: l.port) (
    lib.concatMap (name: feature name server.${name}) features
    ++ lib.concatMap (route "http") (objects (server.routes or []))
    ++ lib.concatMap (route "tcp") (objects (server.tcpRoutes or []))
  ));
}
