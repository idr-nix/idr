top: {
  config,
  lib,
  options,
  systemdPackage,
  ...
}: let
  inherit (lib) mkOption types;
  inherit (top.idr-lib) isSecret;
  cfg = config.idr.envoy;
  defaultApplyTimeout = 15;
  defaultStartupTimeout = 50;
  coraza = import ./coraza.nix {
    inherit lib;
    inherit (top) idr-lib;
  };
  # Each application has already evaluated its ordered SecLang directives.
  # Multiple replicas of one mesh ID must contribute the same policy.
  contributedPolicy = types.nullOr (types.attrs // {merge = lib.mergeEqualOption;});
  contributedRoutes = mkOption {
    # Compare the whole normalized map. Replicas must agree even when one
    # omits a key for which the other explicitly turns inspection off.
    type = types.attrs // {merge = lib.mergeEqualOption;};
    default = {};
  };
  # Service modules receive no pkgs; the service manager's package tells the
  # machine's system.
  inherit (systemdPackage.stdenv.hostPlatform) system;
  pkgs = top.inputs.nixpkgs.legacyPackages.${system};

  # Whether a location ends with the given fields.
  endsWith = suffix: loc: lib.length loc >= lib.length suffix && lib.drop (lib.length loc - lib.length suffix) loc == suffix;
  # The field at a list's location, its parent and its grandparent.
  at = loc: i: lib.elemAt ([null null] ++ loc) (lib.length loc + 2 - i);
  # Whether a location is inside metadata, which is data for others, whatever
  # its fields are called. Elements of lists appear in locations in brackets.
  below = loc:
    if loc == [] || lib.take 2 loc == ["idr" "envoy"]
    then lib.drop 2 loc
    else below (lib.tail loc);
  inMetadata = loc: lib.elem "metadata" (below loc);
  # Lists that modules add to by name: of resources, a listener's filter
  # chains, and a route table's virtual hosts. Lists of these names elsewhere,
  # such as in metadata, are data.
  structural = loc: let
    field = at loc 1;
    owner = lib.take (lib.length loc - 2) loc;
  in
    lib.any (kind: endsWith ["idr" "envoy" "resources" kind] loc) ["listeners" "clusters" "routes" "secrets"]
    || lib.any (kind: endsWith ["idr" "envoy" "static_resources" kind] loc) ["clusters" "secrets"]
    || (field == "filter_chains" && at loc 3 == "listeners" && structural owner)
    || (field == "virtual_hosts" && ((at loc 3 == "routes" && structural owner) || (at loc 2 == "route_config" && !(inMetadata loc))));

  # In a structural list, elements with the same name merge, in the order in
  # which names first appear, and those without one stay as they are. Other
  # lists concatenate. Applications that share a certificate add the same
  # domain matcher, which Envoy refuses twice, so domain matchers are kept
  # once.
  inherit
    (top.idr-lib.types.jsonMergedBy {
      description = "list of JSON values, merged by name where Envoy's configuration names its elements";
      atomTypes = [top.idr-lib.types.settingsSecret];
      key = loc:
        if structural loc
        then "name"
        else null;
      unique = loc: at loc 1 == "domain_matchers" && at loc 2 == "typed_config" && at loc 3 == "custom_match" && !(inMetadata loc);
    })
    json
    jsonList
    ;

  # Fields that refer to a secret by name, in Envoy 1.40's API.
  secretFields = [
    "tls_certificate_sds_secret_configs"
    "validation_context_sds_secret_config"
    "session_ticket_keys_sds_secret_config"
    "token_secret"
    "hmac_secret"
    "encryption_parameters"
    "credential"
    "client_secret"
  ];

  # Envoy's fields that idr reads, merges by or writes. Envoy also accepts
  # them in lowerCamelCase, which idr would not recognize.
  knownFields =
    secretFields
    ++ [
      "static_resources"
      "dynamic_resources"
      "lds_config"
      "cds_config"
      "socket_address"
      "port_value"
      "additional_addresses"
      "allow_paths"
      "typed_dns_resolver_config"
      "typed_config"
      "filter_chains"
      "filter_chain_matcher"
      "matcher_tree"
      "custom_match"
      "domain_matchers"
      "on_match"
      "fcds_config"
      "route_config_name"
      "config_source"
      "route_config"
      "virtual_hosts"
      "secret_configs"
      "sds_config"
      "generic_secret"
      "tls_certificate"
      "certificate_chain"
      "private_key"
      "path_config_source"
      "per_connection_buffer_limit_bytes"
      "request_body_buffer_limit"
      "per_request_buffer_limit_bytes"
      "default_filter_chain"
      "filter_chain_match"
      "direct_source_prefix_ranges"
      "server_names"
      "destination_port"
      "prefix_ranges"
      "transport_protocol"
      "application_protocols"
      "source_type"
      "source_prefix_ranges"
      "source_ports"
      "address_suffix"
      "suffix_len"
      "address_prefix"
      "prefix_len"
      "environment_variable"
    ];
  lowerCamel = name: let
    words = lib.splitString "_" name;
  in
    lib.head words + lib.concatMapStrings (word: lib.toUpper (lib.substring 0 1 word) + lib.substring 1 (-1) word) (lib.tail words);
  # Names without an underscore, such as credential, are spelled the same.
  camelNames = lib.genAttrs (lib.filter (name: name != lib.toLower name) (map lowerCamel knownFields)) (_: null);
  # Where the configuration writes those fields in lowerCamelCase, outside
  # free-form fields, whose keys are data.
  freeForm = ["metadata" "typed_metadata" "json_format" "typed_json_format" "static_layer" "filter_context"];
  camelCased = path: value:
    if isObject value
    then
      lib.concatLists (lib.mapAttrsToList (field: inner:
        lib.optional (camelNames ? ${field}) "${path}.${field}"
        ++ lib.optionals (!(lib.elem field freeForm)) (camelCased "${path}.${field}" inner))
      value)
    else if lib.isList value
    then lib.concatLists (lib.imap0 (position: inner: camelCased "${path}[${toString position}]" inner) value)
    else [];

  bootstrap = builtins.removeAttrs cfg ["gateways" "package" "args" "drainOnStop" "applyTimeoutSeconds" "startupTimeoutSeconds" "httpRedirect" "meshClusters" "meshTls" "resources" "caSecret" "issued" "ownChains" "hostPorts" "sources" "optionalIngressListeners" "coraza" "signer"];
  # On a mesh-only egress listener, idr picks the
  # filter chain by a matcher that it builds from the chains'
  # filter_chain_match: first by the connection's direct source, so that an
  # application's chains never take, or close, another's connections, then
  # by the other fields in Envoy's order. A chain that names the connection's
  # value comes before one that names none; when nothing below it matches,
  # the connection goes on to wider ranges, then to the chains that name no
  # value, as Envoy's matchers do. A connection from no chain's sources gets
  # nothing.
  egress = cfg.sources != {};
  # A filter chain's key among an application's chains without sources.
  chainKey = listener: chain: builtins.toJSON [(listener.name or "") (chain.name or "")];
  owners = builtins.groupBy (pair: pair.key) (lib.concatLists (lib.mapAttrsToList (id: source:
    map (key: {inherit key id;}) source.chains)
  cfg.sources));
  egressListeners = lib.concatMap (source: source.listeners) (lib.attrValues cfg.sources);
  usedByEgress = listener:
    lib.elem (listener.name or null) egressListeners
    || lib.any (chain: owners ? ${chainKey listener chain}) (listener.filter_chains or []);
  # A listener can serve ingress as soon as IDR publishes any of its
  # sockets. Match port ranges and both of Envoy's socket protocols.
  published = listener: let
    additional = listener.additional_addresses or null;
    sockets = [(listener.address.socket_address or {})] ++ lib.optionals (lib.isList additional) (map (address: address.address.socket_address or {}) additional);
    isPublished = socket: let
      value = socket.port_value or null;
      port =
        if lib.isString value && builtins.match "0*[0-9]{1,5}" value != null
        then lib.toIntBase10 value
        else value;
      protocol = socket.protocol or null;
      proto =
        if protocol == null || protocol == 0
        then "tcp"
        else if protocol == 1
        then "udp"
        else if lib.isString protocol
        then lib.toLower protocol
        else null;
    in
      lib.isInt port
      && lib.any (entry:
        entry.proto
        == proto
        && (
          if lib.isInt entry.port
          then port == entry.port
          else port >= entry.port.from && port <= entry.port.to
        ))
      config.idr.network.published;
  in
    lib.any isPublished sockets;
  publishedEgress = lib.filter (listener: usedByEgress listener && published listener) cfg.resources.listeners;
  # The built-in HTTP listener serves ingress even when only local clients reach it.
  ingressListener = listener: (cfg.httpRedirect.enable && (listener.name or null) == "http") || published listener;
  # Only the rendered configuration can depend on effective publications.
  # Keep every egress listener subject to source checks.
  activeListener = listener:
    !(lib.elem (listener.name or null) cfg.optionalIngressListeners)
    || usedByEgress listener
    || published listener
    || lib.any sourced (listener.filter_chains or []);
  # An internal listener has no socket: only a cluster that names it, which
  # scoped routes choose, reaches it, and its connections have no mesh source.
  scopeSources = listener: egress && !(listener ? internal_listener) && (usedByEgress listener || !(ingressListener listener));
  # A null match is none.
  matchOf = chain: let
    match = chain.filter_chain_match or null;
  in
    if match == null
    then {}
    else match;
  # The chain with the ranges of the applications that define it without
  # sources, besides the sources that it names.
  withSources = listener: chain: let
    ids = map (pair: pair.id) (owners.${chainKey listener chain} or []);
    named = (matchOf chain).direct_source_prefix_ranges or null;
  in
    if ids == []
    then chain
    else
      chain
      // {
        filter_chain_match =
          matchOf chain
          // {
            direct_source_prefix_ranges =
              lib.optionals (named != null) (lib.toList named)
              ++ map (id: cfg.sources.${id}.range) ids;
          };
      };
  levels = [
    {
      field = "direct_source_prefix_ranges";
      input = "DirectSourceIPInput";
      kind = "ip";
    }
    {
      field = "destination_port";
      input = "DestinationPortInput";
      kind = "exact";
      none = [0 "0"];
    }
    {
      field = "prefix_ranges";
      input = "DestinationIPInput";
      kind = "ip";
    }
    {
      field = "server_names";
      input = "ServerNameInput";
      kind = "names";
    }
    {
      field = "transport_protocol";
      input = "TransportProtocolInput";
      kind = "exact";
      none = [""];
    }
    {
      field = "application_protocols";
      input = "ApplicationProtocolInput";
      kind = "protocols";
    }
    {
      field = "source_type";
      input = "SourceTypeInput";
      kind = "type";
      none = [0 "ANY"];
    }
    {
      field = "source_prefix_ranges";
      input = "SourceIPInput";
      kind = "ip";
    }
    {
      field = "source_ports";
      input = "SourcePortInput";
      kind = "exact";
    }
  ];
  matchFields = map (level: level.field) levels;
  # IP ranges, read as Envoy reads them, with the bits after the prefix
  # cleared, so that equal ranges have one key. Null for one that Envoy would
  # refuse.
  hexDigits = "^[0-9a-fA-F]{1,4}$";
  power = bits: lib.foldl' (n: _: n * 2) 1 (lib.genList (x: x) bits);
  # By a group's width, the mask of its first bits, by their number.
  masks = lib.genAttrs ["8" "16"] (width: lib.genList (bits: power (lib.toInt width) - power (lib.toInt width - bits)) (lib.toInt width + 1));
  masked = width: prefix: values:
    lib.imap0 (index: value: let
      bits = lib.max 0 (lib.min width (prefix - index * width));
    in
      builtins.bitAnd value (lib.elemAt masks.${toString width} bits))
    values;
  number = text: lib.isString text && builtins.match "0|[1-9][0-9]*" text != null;
  ipv4 = text: let
    octets = lib.splitString "." text;
  in
    if lib.length octets == 4 && lib.all (octet: number octet && lib.stringLength octet <= 3 && lib.toInt octet < 256) octets
    then map lib.toInt octets
    else null;
  ipv6 = text: let
    halves = lib.splitString "::" text;
    # Groups, with an IPv4 address only as the address's last.
    groups = last: part: let
      written =
        if part == ""
        then []
        else lib.splitString ":" part;
    in
      lib.concatLists (lib.imap1 (index: group:
        if lib.hasInfix "." group
        then let
          octets = ipv4 group;
        in
          if octets == null || !last || index != lib.length written
          then ["x"]
          else map (pair: lib.toHexString (lib.elemAt octets pair * 256 + lib.elemAt octets (pair + 1))) [0 2]
        else [group])
      written);
    front = groups (lib.length halves == 1) (lib.head halves);
    back = groups true (lib.last halves);
    # A `::` stands for at least one group.
    missing = 8 - lib.length front - lib.length back;
    all =
      if lib.length halves == 1
      then front
      else if missing >= 1
      then front ++ lib.genList (_: "0") missing ++ back
      else [];
  in
    if lib.length halves <= 2 && lib.length all == 8 && lib.all (group: builtins.match hexDigits group != null) all
    then map lib.fromHexString all
    else null;
  cidr = range: let
    address = range.address_prefix or null;
    length = range.prefix_len or 0;
    prefix =
      if lib.isInt length
      then length
      else if number length && lib.stringLength length <= 3
      then lib.toInt length
      else -1;
    v4 =
      if lib.isString address
      then ipv4 address
      else null;
    v6 =
      if lib.isString address && v4 == null
      then ipv6 address
      else null;
  in
    if !(lib.isAttrs range) || lib.attrNames (builtins.removeAttrs range ["address_prefix" "prefix_len"]) != [] || prefix < 0
    then null
    else if v4 != null && prefix <= 32
    then {
      key = "${lib.concatMapStringsSep "." toString (masked 8 prefix v4)}/${toString prefix}";
      value = {
        address_prefix = lib.concatMapStringsSep "." toString (masked 8 prefix v4);
        prefix_len = prefix;
      };
    }
    else if v6 != null && prefix <= 128
    then let
      address = lib.concatMapStringsSep ":" (group: lib.toLower (lib.toHexString group)) (masked 16 prefix v6);
    in {
      key = "${address}/${toString prefix}";
      value = {
        address_prefix = address;
        prefix_len = prefix;
      };
    }
    else null;
  # The values that a chain names for a level, each as its key and value,
  # or null for one that Envoy would refuse, which fails evaluation.
  entriesOf = level: chain: let
    value = (matchOf chain).${level.field} or null;
    values =
      if value == null
      then []
      else lib.filter (value: !(lib.elem value (level.none or []))) (lib.toList value);
    entry = value:
      if value == null
      then null
      else if level.kind == "ip"
      then cidr value
      else if level.kind == "type"
      then let
        type =
          {
            "1" = "SAME_IP_OR_LOOPBACK";
            SAME_IP_OR_LOOPBACK = "SAME_IP_OR_LOOPBACK";
            "2" = "EXTERNAL";
            EXTERNAL = "EXTERNAL";
          }
          .${
            toString value
          }
          or null;
      in
        if type == null
        then null
        else {
          key = type;
          value = type;
        }
      # Envoy compares server names in lowercase.
      else if level.kind == "names"
      then
        if lib.isString value
        then {
          key = lib.toLower value;
          inherit value;
        }
        else null
      else if lib.isString value || lib.isInt value
      then {
        key = toString value;
        inherit value;
      }
      else null;
  in
    map entry values;
  # The values that a chain names for a level, by their keys; none for any.
  valuesOf = level: chain: lib.listToAttrs (map (entry: lib.nameValuePair entry.key entry.value) (lib.filter (entry: entry != null) (entriesOf level chain)));
  invalid = level: chain: lib.elem null (entriesOf level chain);
  sourced = chain: valuesOf (lib.head levels) chain != {};
  typedInput = type: {
    name = type;
    typed_config."@type" = "type.googleapis.com/envoy.extensions.matching.common_inputs.network.v3.${type}";
  };
  # A chain without a name fails evaluation.
  chainAction = chain: {
    action = {
      name = chain.name or "";
      typed_config = {
        "@type" = "type.googleapis.com/google.protobuf.StringValue";
        value = chain.name or "";
      };
    };
  };
  predicate = input: match: {
    single_predicate = {
      input = typedInput input;
      value_match = match;
    };
  };
  # A level's chains: by each value that they name, with the value, and the
  # chains that name none. Grouped at once, so that the cost grows with the
  # chains, not with their square.
  split = level: chains: let
    entries =
      map (chain: {
        inherit chain;
        values = valuesOf level chain;
      })
      chains;
    pairs = lib.concatMap (entry:
      lib.mapAttrsToList (key: value: {
        inherit key value;
        inherit (entry) chain;
      })
      entry.values)
    entries;
  in {
    groups = lib.mapAttrs (_: group: {
      chains = map (pair: pair.chain) group;
      inherit ((lib.head group)) value;
    }) (builtins.groupBy (pair: pair.key) pairs);
    unnamed = map (entry: entry.chain) (lib.filter (entry: entry.values == {}) entries);
  };
  # What a connection that reaches this point of the levels gets: a chain, a
  # matcher, or null for nothing.
  tree = chains: levels:
    if levels == []
    then
      if chains == []
      then null
      else chainAction (lib.head chains)
    else let
      level = lib.head levels;
      rest = lib.tail levels;
      parts = split level chains;
      # Values that lead to the same chains share one entry, where the
      # matcher takes several, and one subtree.
      shared =
        lib.attrValues (builtins.groupBy (group: builtins.toJSON (map (chain: chain.name or "") group.chains))
          (lib.mapAttrsToList (key: group: group // {inherit key;}) parts.groups));
      branches = lib.filter (branch: branch.onMatch != null) (map (groups: {
          keys = map (group: group.key) groups;
          values = map (group: group.value) groups;
          onMatch = tree (lib.head groups).chains rest;
        })
        shared);
      fallback = tree parts.unnamed rest;
      node = matcher: {matcher = matcher // lib.optionalAttrs (fallback != null) {on_no_match = fallback;};};
    in
      if parts.groups == {}
      then tree chains rest
      else if branches == []
      then fallback
      else if level.kind == "ip"
      then
        node {
          matcher_tree = {
            input = typedInput level.input;
            custom_match = {
              name = "ranges";
              typed_config = {
                "@type" = "type.googleapis.com/xds.type.matcher.v3.IPMatcher";
                range_matchers =
                  map (branch: {
                    ranges = branch.values;
                    on_match = branch.onMatch;
                  })
                  branches;
              };
            };
          };
        }
      else if level.kind == "exact"
      then
        node {
          matcher_tree = {
            input = typedInput level.input;
            exact_match_map.map = lib.listToAttrs (lib.concatMap (branch: map (key: lib.nameValuePair key branch.onMatch) branch.keys) branches);
          };
        }
      else if level.kind == "names"
      then
        node {
          matcher_tree = {
            input = typedInput level.input;
            custom_match = {
              name = "server-names";
              typed_config = {
                "@type" = "type.googleapis.com/xds.type.matcher.v3.ServerNameMatcher";
                domain_matchers =
                  map (branch: {
                    domains = branch.keys;
                    on_match = branch.onMatch;
                  })
                  branches;
              };
            };
          };
        }
      else if level.kind == "protocols"
      then let
        # Envoy's input lists the client's protocols in its order, as
        # 'h2','http/1.1'. The first one that a chain names decides.
        protocols = lib.concatMap (branch: branch.keys) branches;
        offers = protocol: predicate level.input {contains = "'${protocol}'";};
        # A regular expression matches the whole input.
        before = other: protocol:
          predicate level.input {
            safe_regex = {
              google_re2 = {};
              regex = ".*'${lib.escapeRegex other}'.*'${lib.escapeRegex protocol}'.*";
            };
          };
        first = protocol: let
          others = lib.remove protocol protocols;
        in
          if others == []
          then offers protocol
          else {and_matcher.predicate = [(offers protocol)] ++ map (other: {not_matcher = before other protocol;}) others;};
      in
        node {
          matcher_list.matchers =
            map (branch: {
              predicate =
                if lib.length branch.keys == 1
                then first (lib.head branch.keys)
                else {or_matcher.predicate = map first branch.keys;};
              on_match = branch.onMatch;
            })
            branches;
        }
      else let
        # The source type: only local connections have one, `local`.
        local = predicate level.input {exact = "local";};
      in
        node {
          matcher_list.matchers = lib.concatMap (branch:
            map (key: {
              predicate =
                if key == "EXTERNAL"
                then {not_matcher = local;}
                else local;
              on_match = branch.onMatch;
            })
            branch.keys)
          branches;
        };
  # Chains that match the same connections, which Envoy refuses as filter
  # chain matches and a matcher would leave to the first.
  sameMatches = chains: levels:
    if levels == []
    then lib.optional (lib.length chains > 1) (map (chain: chain.name or "unnamed") chains)
    else let
      parts = split (lib.head levels) chains;
    in
      lib.concatLists (lib.mapAttrsToList (_: group: sameMatches group.chains (lib.tail levels)) parts.groups)
      ++ sameMatches parts.unnamed (lib.tail levels);
  # The egress's listeners, with the chains' sources and the matcher that
  # picks them; their matches go into it. A chain without sources, which
  # fails evaluation, is left out, so that no connection reaches it.
  egressListener = listener: let
    chains = map (withSources listener) listener.filter_chains;
    picked = tree (lib.filter sourced chains) levels;
  in
    if listener ? filter_chain_matcher || picked == null || !(picked ? matcher)
    then listener // {filter_chains = chains;}
    else
      listener
      // {
        filter_chain_matcher = picked.matcher;
        filter_chains = map (chain: builtins.removeAttrs chain ["filter_chain_match"]) chains;
      };
  # A wider HTTP chain may serve other callers while a more-specific chain
  # takes every connection from this one. Use the same normalized matches as
  # the listener's matcher. More-specific ranges shadow the wider chain only
  # where their remaining match conditions cover its traffic.
  prefixAt = length: range: cidr (range.value // {prefix_len = length;});
  encloses = wider: narrower:
    wider.value.prefix_len <= narrower.value.prefix_len && (prefixAt wider.value.prefix_len narrower).key == wider.key;
  covered = region: ranges:
    lib.any (other: encloses other region) ranges
    || (let
      inside = lib.filter (encloses region) ranges;
      child = prefixAt (region.value.prefix_len + 1);
      halves = builtins.groupBy (range: (child range).key) inside;
    in
      lib.length (lib.attrNames halves) == 2 && lib.all (part: covered (child (lib.head part)) part) (lib.attrValues halves));
  canReach = listener: chain: caller: let
    app = cidr caller;
    sourceRanges = item:
      map cidr (lib.attrValues (valuesOf (lib.head levels) (withSources listener item)));
    coversMatches = other:
      lib.all (level: let
        accepts = valuesOf level other;
        required = valuesOf level chain;
        # The server-name matcher tests suffixes on dot boundaries. A
        # wildcard also includes more-specific wildcard subdomains.
        coversName = name:
          lib.any (pattern: let
            suffix = lib.removePrefix "*" pattern;
          in
            pattern
            == name
            || (pattern == "*" && name != "")
            || (lib.hasPrefix "*." pattern && name != suffix && lib.hasSuffix suffix name))
          (lib.attrNames accepts);
        ranges = map cidr (lib.attrValues accepts);
      in
        if accepts == {}
        then true
        else if required == {}
        then false
        else if level.kind == "names"
        then lib.all coversName (lib.attrNames required)
        else if level.kind == "ip"
        then lib.all (range: covered (cidr range) ranges) (lib.attrValues required)
        else builtins.intersectAttrs accepts required == required) (lib.tail levels);
    competing = lib.concatMap sourceRanges (lib.filter (other: (other.name or null) != (chain.name or null) && coversMatches other) (listener.filter_chains or []));
    serves = range: let
      part =
        if encloses app range
        then range
        else app;
    in
      (encloses app range || encloses range app)
      && !covered part (lib.filter (other: other.value.prefix_len > range.value.prefix_len) competing);
  in
    app != null && lib.any serves (sourceRanges chain);
  inspected = coraza.render {
    inherit (cfg) resources;
    staticClusters = bootstrap.static_resources.clusters or [];
    attachments = cfg.coraza;
    forwardProxyListeners = config.idr.forwardProxy.listeners;
    inherit (config.idr.coraza) port;
    service = unit;
    callers = lib.mapAttrsToList (service: source: {
      inherit service;
      inherit (source) range listeners corazaRoutes boundListeners;
      policy = source.coraza;
    }) (lib.filterAttrs (_: source: source.coraza != null || source.corazaRoutes != {}) cfg.sources);
    inherit canReach;
  };
  # Applications' own chains. On a TCP listener that picks chains by server
  # name, a copy of the chain that an application's names lead to, an exact
  # name before the longest wildcard that covers it, as Envoy picks, with the
  # application's connection manager fields; its names then lead to the copy.
  serverNameMatchers = listener: listener.filter_chain_matcher.matcher_tree.custom_match.typed_config.domain_matchers or null;
  chainFor = matchers: name: let
    claims = lib.concatMap (matcher:
      map (domain: {
        inherit domain;
        chain = matcher.on_match.action.typed_config.value or null;
      }) (matcher.domains or []))
    matchers;
    exact = lib.filter (claim: claim.domain == name) claims;
    covering = lib.filter (claim: claim.domain == "*" || (lib.hasPrefix "*." claim.domain && lib.hasSuffix (lib.removePrefix "*" claim.domain) name)) claims;
    longest =
      lib.foldl' (best: claim:
        if best == null || lib.stringLength claim.domain > lib.stringLength best.domain
        then claim
        else best)
      null
      covering;
  in
    if exact != []
    then (lib.head exact).chain
    else if longest != null
    then longest.chain
    else null;
  ownChain = id: request: listener: let
    matchers = serverNameMatchers listener;
    # The same service's instances may each give them.
    serverNames = lib.unique request.serverNames;
    bases = lib.unique (map (chainFor matchers) serverNames);
    base = lib.findFirst (chain: chain.name or null == lib.head bases) null (listener.filter_chains or []);
    name = "${id}-${listener.name}";
    manager = "envoy.filters.network.http_connection_manager";
  in {
    ok = matchers != null && lib.length bases == 1 && base != null && lib.any (filter: filter.name or null == manager) (base.filters or []);
    listener =
      listener
      // {
        filter_chains =
          listener.filter_chains
          ++ [
            (base
              // {
                inherit name;
                filters = map (filter:
                  if filter.name or null == manager
                  then filter // {typed_config = lib.recursiveUpdate filter.typed_config request.connectionManager;}
                  else filter)
                base.filters;
              })
          ];
        filter_chain_matcher = lib.recursiveUpdate listener.filter_chain_matcher {
          matcher_tree.custom_match.typed_config.domain_matchers =
            lib.filter (matcher: matcher.domains or [] != []) (map (matcher: matcher // {domains = lib.subtractLists serverNames (matcher.domains or []);}) matchers)
            ++ [
              {
                domains = serverNames;
                on_match.action = {
                  inherit name;
                  typed_config = {
                    "@type" = "type.googleapis.com/google.protobuf.StringValue";
                    value = name;
                  };
                };
              }
            ];
        };
      };
  };
  # The requests that a listener serves, which are TCP listeners'.
  ownChainsOf = listener:
    lib.filter (id: !(listener ? udp_listener_config) && lib.elem (listener.name or null) cfg.ownChains.${id}.listeners) (lib.attrNames cfg.ownChains);
  withOwnChains = listener:
    lib.foldl' (current: id: let
      made = ownChain id cfg.ownChains.${id} current;
    in
      if made.ok
      then made.listener
      else current)
    listener (ownChainsOf listener);
  unmadeChains = lib.concatMap (listener:
    map (id: "${id} on listener ${listener.name or "?"}") (lib.filter (id: !(ownChain id cfg.ownChains.${id} listener).ok) (ownChainsOf listener)))
  served.listeners;
  served =
    if egress
    then
      inspected.resources
      // {
        listeners = map (listener:
          if listener ? filter_chains && scopeSources listener
          then egressListener listener
          else listener)
        (lib.filter activeListener inspected.resources.listeners);
      }
    else inspected.resources;
  addOwnChains = input: input // {listeners = map withOwnChains input.listeners;};
  resources = addOwnChains served;
  # What evaluation refuses on an egress, by the listeners as written.
  unshared = lib.concatMap (listener: let
    chains = map (withSources listener) (listener.filter_chains or []);
    problem = text: "listener ${listener.name or "unnamed"}: ${text}";
    chainName = chain: chain.name or "unnamed";
  in
    lib.optionals (scopeSources listener && activeListener listener) (
      lib.optional (listener ? filter_chain_matcher) (problem "idr builds its filter_chain_matcher from the filter chains' filter_chain_match, to pick by their sources first")
      ++ lib.optional ((listener.default_filter_chain or null) != null) (problem "its default_filter_chain takes connections whatever their source")
      # Such as a UDP proxy's, which listener filters handle.
      ++ lib.optional (chains == []) (problem "it has no filter chains, so its connections match no source")
      ++ lib.optional ((listener.fcds_config or null) != null) (problem "it discovers its filter chains, whose sources evaluation cannot check")
      ++ map (chain: problem "filter chain ${chainName chain} matches no source; define it in the workload's idr.envoy.gateways.<name>.egress.envoy, or set its direct_source_prefix_ranges") (lib.filter (chain: !(sourced chain)) chains)
      ++ map (chain: problem "a filter chain has no name, which the matcher needs") (lib.filter (chain: !(lib.isString (chain.name or null)) || chain.name == "") chains)
      ++ map (chain: problem "filter chain ${chainName chain} matches on address_suffix or suffix_len, which Envoy does not implement") (lib.filter (chain: (matchOf chain) ? address_suffix || (matchOf chain) ? suffix_len) chains)
      ++ lib.concatMap (chain: let
        unknown = lib.attrNames (builtins.removeAttrs (matchOf chain) (matchFields ++ ["address_suffix" "suffix_len"]));
      in
        lib.optional (unknown != []) (problem "filter chain ${chainName chain} matches on ${lib.concatStringsSep ", " unknown}, which the matcher does not know")
        ++ map (level: problem "filter chain ${chainName chain} has a value of ${level.field} that Envoy does not take") (lib.filter (level: invalid level chain) levels))
      chains
      ++ map (names: problem "filter chains ${lib.concatStringsSep ", " names} match the same connections") (lib.unique (sameMatches chains levels))
    ))
  cfg.resources.listeners;
  # As written: on an egress, the filter chains' matches go into the matcher.
  camelFields = camelCased "idr.envoy" bootstrap ++ camelCased "idr.envoy.resources" cfg.resources;
  routes = lib.listToAttrs (map (route: lib.nameValuePair route.name route) resources.routes);
  secrets = map (secret: secret.name) resources.secrets;

  # Domains that a listener's server name matcher sends to several filter
  # chains, which Envoy refuses, each with those chains.
  repeatedDomains = lib.concatMap (listener: let
    matchers = listener.filter_chain_matcher.matcher_tree.custom_match.typed_config.domain_matchers or [];
    claims = lib.concatMap (matcher:
      map (domain: {
        inherit domain;
        chain = matcher.on_match.action.typed_config.value or "?";
      }) (matcher.domains or []))
    matchers;
  in
    lib.mapAttrsToList (domain: claimed: "${domain} in listener ${listener.name or "?"}: ${lib.concatMapStringsSep ", " (claim: claim.chain) claimed}")
    (lib.filterAttrs (_: claimed: lib.length claimed > 1) (lib.groupBy (claim: claim.domain) claims)))
  resources.listeners;

  # Route tables, and secrets, whose names Envoy's statistics spell the same.
  statCollisions = lib.concatMap (names:
    lib.filter (group: lib.length group > 1)
    (lib.attrValues (lib.groupBy (lib.replaceStrings ["://" ":/" ":"] ["_" "_" "_"]) (lib.unique names))))
  [(map (route: route.name) resources.routes) secrets];

  # Filter chains that a listener's matcher leads to but that the listener
  # lacks, which Envoy accepts and then closes those connections. A listener
  # that discovers its filter chains (FCDS) may have them elsewhere.
  missingChains = lib.concatMap (listener: let
    actions = value:
      if isObject value
      then
        lib.optional (lib.isString (value.action.typed_config.value or null)) value.action.typed_config.value
        ++ lib.concatMap actions (lib.attrValues value)
      else if lib.isList value
      then lib.concatMap actions value
      else [];
    chains = map (chain: chain.name or null) (listener.filter_chains or []);
    missing = lib.subtractLists chains (lib.unique (actions (listener.filter_chain_matcher or {})));
  in
    lib.optional (missing != [] && (listener.fcds_config or null) == null) "listener ${listener.name or "?"}: ${lib.concatStringsSep ", " missing}")
  resources.listeners;

  # Route tables that turn on an HTTP filter by its per-filter configuration
  # that a connection manager serving them lacks. Envoy ignores such
  # configuration, so a filter that guards the routes, such as an
  # authorization check, would not run. A filter that the manager has must
  # also be in the filters of each of its upgrades, which take upgraded
  # requests instead. As written: idr's own filters, such as Coraza's, come
  # later.
  unguarded = let
    httpManager = filter: (filter.typed_config."@type" or null) == "type.googleapis.com/envoy.extensions.filters.network.http_connection_manager.v3.HttpConnectionManager";
    tables = lib.listToAttrs (map (table: lib.nameValuePair table.name table) cfg.resources.routes);
    names = filters: map (filter: filter.name or "") filters;
    optional = settings:
      (settings."@type" or null)
      == "type.googleapis.com/envoy.config.route.v3.FilterConfig"
      && (settings.is_optional or settings.isOptional or false) == true;
    # Per-filter configuration at any depth of a table, outside metadata, as
    # on virtual hosts, routes, weighted clusters and matchers' routes.
    enabled = value:
      if isObject value
      then
        lib.concatLists (lib.mapAttrsToList (field: inner:
          if lib.elem field ["typed_per_filter_config" "typedPerFilterConfig"] && isObject inner
          then
            lib.mapAttrsToList (name: settings: {
              inherit name;
              required = !(isObject settings && optional settings);
            }) (lib.filterAttrs (_: settings: !(isObject settings && (settings.disabled or false) == true)) inner)
          else if lib.elem field ["metadata" "typed_metadata" "typedMetadata"]
          then []
          else enabled inner)
        value)
      else if lib.isList value
      then lib.concatMap enabled value
      else [];
    check = listener: chain: filter: let
      manager = filter.typed_config;
      table = manager.route_config or manager.routeConfig or (tables.${manager.rds.route_config_name or ""} or {});
      filters = names (manager.http_filters or manager.httpFilters or []);
      upgrades = lib.filter (upgrade: upgrade != []) (map (upgrade: names (upgrade.filters or [])) (manager.upgrade_configs or manager.upgradeConfigs or []));
      wanted = enabled table;
      lacking = lib.subtractLists filters (lib.unique (names (lib.filter (entry: entry.required) wanted)));
      skipped = lib.filter (name: lib.elem name filters && lib.any (upgrade: !(lib.elem name upgrade)) upgrades) (lib.unique (names wanted));
    in
      lib.optional (lacking != [] || skipped != []) "listener ${listener.name or "?"}, filter chain ${chain.name or "unnamed"}, route table ${table.name or "inline"}: ${lib.concatStringsSep ", " (lacking ++ map (name: "${name} (in upgrades)") skipped)}";
  in
    lib.concatMap (listener:
      lib.concatMap (chain: lib.concatMap (check listener chain) (lib.filter httpManager (chain.filters or [])))
      ((listener.filter_chains or []) ++ lib.optional ((listener.default_filter_chain or null) != null) listener.default_filter_chain))
    cfg.resources.listeners;

  # A store path, such as a file that Nix writes, is data rather than an
  # object.
  isObject = value: lib.isAttrs value && !(value ? outPath);
  collect = value:
    if isSecret value
    then [value]
    else if isObject value
    then lib.concatLists (lib.mapAttrsToList (field: inner: lib.optionals (field != "metadata") (collect inner)) value)
    else if lib.isList value
    then lib.concatMap collect value
    else [];
  # Envoy reads the secrets of the bootstrap only when a new Envoy starts. The
  # files of all others take the name of their content, so that the resources
  # that refer to them change with them: Envoy then reports whether it applied
  # each change.
  staticReferences = lib.unique (collect bootstrap);
  # The signer's intermediate is renewed each day while Envoy runs, which no
  # resource follows: the signer reads the file under its plain name.
  # Source matching changes no credentials. Its publication check needs
  # the enabled units, whose names depend on secret subscriptions.
  references = lib.unique (staticReferences ++ collect (addOwnChains inspected.resources) ++ lib.optional cfg.signer.issue signerCa);
  inherit (config.idr.telemetry) collecting networkNamespace;
  # Only the supervisor can read the default private admin socket. A TCP
  # listener with a known address can be scraped directly in the namespace.
  metricsEndpoint = let
    socket = bootstrap.admin.address.socket_address or {};
    host = socket.address or null;
    address =
      if host == "localhost"
      then "127.0.0.1"
      else if lib.isString host
      then top.idr-lib.listenerAddress host
      else null;
    value = socket.port_value or null;
    port =
      if lib.isString value && builtins.match "[0-9]+" value != null
      then lib.toIntBase10 value
      else value;
  in
    if address != null && lib.isInt port && port > 0 && port <= 65535
    then {
      inherit address port;
      path = "/stats/prometheus";
      interval = "15s";
    }
    else null;
  writeMetrics = collecting && metricsEndpoint == null;
  metricsDirectory = "${unit}-metrics";
  metricsFile = "/run/${metricsDirectory}/envoy.prom";
  # The reload targets of the secrets Envoy uses.
  targets = lib.unique (map (secret: secret.reloadTarget) (references ++ lib.optional (cfg.caSecret != null) cfg.caSecret));
  kind = secret:
    if lib.elem secret staticReferences
    then "static"
    else "versioned";
  hashed = text: builtins.substring 0 16 (builtins.hashString "sha256" text);
  credential = secret: "secret-${hashed secret.path}";

  # idr's systemd module names the unit. Without it, the directory of the
  # configuration data has its name, unless a service on the way has the
  # empty name.
  unit = config.systemd.unitName or (baseNameOf (dirOf config.configData."envoy.json".path));
  # The configuration as one store path, so that an operation reads one
  # generation even while a deployment switches to another.
  stored = lib.mapAttrs (name: pkgs.writeText (baseNameOf name)) files;
  # Building the configuration validates it.
  validated = (import ./validation.nix {inherit pkgs lib;}).validated {
    config = stored."validate.json";
    inherit (stored) command;
  };
  directory = pkgs.linkFarm "idr-envoy-configuration" (stored
    // {
      coraza-load = config.idr.coraza.loader;
      # Issues the certificates of a service with caSecret; nothing otherwise.
      ca-helper =
        if cfg.caSecret != null
        then ca
        else lib.getExe' (pkgs.callPackage ./supervisor {}) "idr-envoy-no-ca";
    }
    # A build for another platform cannot run Envoy.
    // lib.optionalAttrs (pkgs.stdenv.buildPlatform.canExecute pkgs.stdenv.hostPlatform) {inherit validated;});
  # Pin the generation for all startup commands, including the privileged CA
  # and secret commands. Only root can change this link, even if /etc switches
  # generations while the service starts.
  startDirectory = "/run/idr/envoy-start/${unit}";
  runtimeDirectory = "idr-envoy-${unit}";
  runtime = "/run/${runtimeDirectory}";
  # The service's mesh and ID, as the mesh names their directories.
  identity = "${lib.replaceStrings [":"] ["-"] (toString config.idr.mesh.ipv6Prefix)}-${config.idr.mesh.id}";
  # The CA and the certificates that this service issues, readable by root
  # only, for its current mesh and service ID. No runtime directory's name
  # leads there.
  issuing = "/var/lib/idr-mesh-ca/envoy/${unit}/${identity}";
  # Where root proposes the shared CA, and where netd keeps it.
  inherit (config.idr.mesh) sharedDirectory;
  proposal = "${sharedDirectory}/proposals/ca.json";
  sharedCa = "${sharedDirectory}/values/${config.idr.mesh.id}/ca.json";
  # The CAs that every instance and application reporting on ca rely on.
  reliedCa = "${sharedDirectory}/relied/ca.json";
  domains = lib.unique cfg.issued;
  # Envoy's certificates, for whatever ID, so that a reload finds them
  # also before the mesh has prepared a new one.
  issuedDirectory = "/var/lib/idr-mesh/envoy/issued/${unit}";
  issuedFile = domain: "${issuedDirectory}/${hashed domain}.pem";
  # The intermediate CA of the supervisor's certificate signer, whose file
  # keeps its name across renewals: the signer reads it again once it changes.
  # Hostname certificates use hexadecimal labels and filenames.
  signerLabel = "signer-intermediate";
  signerFile = "${issuedDirectory}/${signerLabel}.pem";
  signerCa = cfg.caSecret // {path = signerFile;};
  signerMaxNames = lib.max cfg.signer.maxNames (lib.length cfg.signer.clients);
  signerSocket = "${runtime}/certificates.sock";
  signerCluster = "idr-certificates";
  # Each file in a directory of its own, which Envoy watches: a change to one
  # makes Envoy read no other.
  routeFile = name: "xds/routes/${hashed name}/route.json";
  secretFile = name: "xds/secrets/${hashed name}/secret.json";
  fileSource = path: {
    path_config_source = {
      inherit path;
      watched_directory.path = dirOf path;
    };
    resource_api_version = "V3";
  };
  source = file: fileSource "${runtime}/${file}";

  # Each subscription identifies one declared peer at one application port.
  # Clusters using different TLS or HTTP settings can share the assignment.
  endpointName = target: "idr-mesh-${target.peer}-${toString target.port}";
  meshCluster = name: target: let
    subscription = endpointName target;
  in {
    inherit name;
    type = "EDS";
    eds_cluster_config = {
      service_name = subscription;
      eds_config = source "xds/endpoints/${subscription}/endpoints.json";
    };
    common_lb_config.healthy_panic_threshold.value = 0;
  };
  # The build and on-machine configuration checks can run before the first
  # live endpoint file exists. Validate the same EDS cluster with an empty
  # assignment in the store.
  validateCluster = cluster: let
    target = cfg.meshClusters.${cluster.name or ""} or null;
  in
    if target == null
    then cluster
    else let
      assignment = pkgs.writeText "mesh-endpoints.json" (builtins.toJSON {
        version_info = "empty";
        resources = [
          {
            "@type" = "type.googleapis.com/envoy.config.endpoint.v3.ClusterLoadAssignment";
            cluster_name = endpointName target;
          }
        ];
      });
    in
      lib.recursiveUpdate cluster {eds_cluster_config.eds_config = fileSource (toString assignment);};

  # Secret references become files; validation reads the staged ones, which
  # are only installed once valid. Route tables and secrets of resources,
  # referred to by name, are loaded from their files when dynamic, and are
  # inlined otherwise, for validation.
  prepare = dynamic: let
    secretReference = reference:
      if lib.isAttrs reference && lib.elem (reference.name or null) secrets && !(reference ? sds_config) && dynamic
      then reference // {sds_config = source (secretFile reference.name);}
      else reference;
    routeTable = value: let
      name = value.rds.route_config_name or null;
    in
      if lib.isString name && routes ? ${name} && !(value.rds ? config_source)
      then
        if dynamic
        then value // {rds = value.rds // {config_source = source (routeFile name);};}
        else builtins.removeAttrs value ["rds"] // {route_config = routes.${name};}
      else value;
    walk = value:
      if isSecret value
      then {
        filename = "${runtime}/${
          if dynamic
          then "secrets"
          else "staged"
        }/${credential value}";
      }
      else if isObject value
      then
        lib.mapAttrs (field: inner:
          # Metadata is data for others, whatever its fields are called.
            if field == "metadata"
            then inner
            else if lib.elem field secretFields
            then
              if lib.isList inner
              then map secretReference (walk inner)
              else secretReference (walk inner)
            # The generic secret formatter's secrets, by the name of %SECRET()%.
            else if field == "secret_configs" && lib.isAttrs inner
            then lib.mapAttrs (_: secretReference) (walk inner)
            else walk inner) (routeTable value)
      else if lib.isList value
      then map walk value
      else value;
  in
    walk;

  # A discovery response, as Envoy reads it from a file. The supervisor gives
  # it its version when it installs it.
  response = type: items:
    builtins.toJSON {
      resources = map (item: {"@type" = "type.googleapis.com/${type}";} // prepare true item) items;
    };

  supervisor = lib.getExe (pkgs.callPackage ./supervisor {});
  # Issues the certificates of a service with caSecret, as root.
  ca = lib.getExe top.self.packages.${system}.idr-mesh-ca;
  files =
    {
      "envoy.json" = let
        prepared = prepare true bootstrap;
      in
        builtins.toJSON (prepared
          // {
            dynamic_resources =
              (prepared.dynamic_resources or {})
              // {
                lds_config = source "xds/listeners/lds.json";
                cds_config = source "xds/clusters/cds.json";
              };
          });
      "validate.json" = let
        prepared = prepare false bootstrap;
        static = prepared.static_resources or {};
      in
        builtins.toJSON (prepared
          // {
            static_resources =
              static
              // lib.genAttrs ["listeners" "clusters" "secrets"] (kind:
                (static.${kind} or [])
                ++ map (prepare false) (
                  if kind == "clusters"
                  then map validateCluster resources.clusters
                  else resources.${kind}
                ));
          });
      command = lib.concatLines ([(lib.getExe cfg.package)] ++ cfg.args);
      "secrets.json" = builtins.toJSON (map (secret: {
          source = toString secret.path;
          name = credential secret;
          kind = kind secret;
        })
        references);
      "xds/listeners/lds.json" = response "envoy.config.listener.v3.Listener" resources.listeners;
      "xds/clusters/cds.json" = response "envoy.config.cluster.v3.Cluster" resources.clusters;
    }
    // lib.optionalAttrs (cfg.caSecret != null) {
      "certificates.json" = builtins.toJSON {
        inherit unit;
        secret = toString cfg.caSecret.path;
        current = sharedCa;
        relied = reliedCa;
        inherit proposal;
        drafts = "/var/lib/idr-mesh/drafts";
        # The mesh's command, by the path that its NixOS module keeps.
        mesh = "/etc/idr-mesh/bin/idr-mesh";
        state = issuing;
        inherit issuedDirectory;
        # Without a limit: an egress signs for whatever domains its
        # applications have.
        issued =
          map (domain: {
            label = hashed domain;
            names = [domain];
            combined = issuedFile domain;
          })
          domains
          ++ lib.optional cfg.signer.issue {
            label = signerLabel;
            names = [];
            ca = true;
            days = 3;
            combined = signerFile;
          };
      };
    }
    // lib.optionalAttrs cfg.signer.issue {
      "signer.json" = builtins.toJSON {
        intermediate = "${runtime}/secrets/${credential signerCa}";
        maxNames = signerMaxNames;
        inherit (cfg.signer) clients;
      };
    }
    // lib.mapAttrs' (name: route:
      lib.nameValuePair (routeFile name) (response "envoy.config.route.v3.RouteConfiguration" [route]))
    routes
    // lib.listToAttrs (map (secret:
      lib.nameValuePair (secretFile secret.name) (response "envoy.extensions.transport_sockets.tls.v3.Secret" [secret]))
    resources.secrets);
in {
  _class = "service";
  key = toString ./service-module.nix;
  imports = [top.self.modules.service.preset top.self.modules.service.envoy-gateways top.self.modules.service.coraza top.self.modules.service.telemetry (lib.modules.importApply ./forward-proxy.nix top) (lib.modules.importApply ./mesh-tls.nix top)];

  options.idr.envoy = mkOption {
    description = ''
      Envoy's bootstrap configuration, in Envoy's own format. A change starts a
      new Envoy process that takes over the listeners. In the lists of
      listeners, clusters, route tables, secrets, filter chains and virtual
      hosts, elements with the same `name` merge; other lists concatenate. A
      secret reference in place of a data source becomes a file that Envoy
      reads.
    '';
    default = {};
    type = types.submodule {
      freeformType = types.attrsOf json;
      options = {
        coraza = {
          ingressBefore = mkOption {
            type = types.listOf types.nonEmptyStr;
            default = [];
            description = "Insert ingress inspection before the first of these HTTP filter names in each chain, defaulting to the terminal filter.";
          };
          routes = mkOption {
            type = types.attrsOf (types.attrsOf (types.attrsOf top.idr-lib.types.corazaPolicy));
            default = {};
            description = "Coraza policies for gateway-owned HTTP routes, by route table, virtual host, and route name.";
          };
          applications = mkOption {
            type = types.attrsOf (types.submodule {
              options = {
                policy = mkOption {type = contributedPolicy;};
                corazaRoutes = contributedRoutes;
                local = mkOption {
                  type = types.bool;
                  default = true;
                };
                routes = mkOption {
                  type = types.listOf types.str;
                  default = [];
                  apply = lib.unique;
                };
                ambiguous = mkOption {
                  type = types.listOf types.str;
                  default = [];
                };
              };
            });
            default = {};
            internal = true;
            description = "Ingress applications' policies and the HTTP routes each contributes to the gateway.";
          };
        };
        package = mkOption {
          type = types.package;
          default = top.self.packages.${system}.envoy;
          defaultText = "idr's Envoy package";
          description = "Envoy package to run. It is not part of the configuration.";
        };
        args = mkOption {
          type = types.listOf types.str;
          default = [];
          example = ["--drain-time-s" "60" "--parent-shutdown-time-s" "90"];
          description = "Additional Envoy command line arguments. They are not part of the configuration.";
        };
        drainOnStop = mkOption {
          type = types.ints.unsigned;
          default = 5;
          description = ''
            Seconds that a stop or restart of the service gives clients first:
            Envoy meanwhile closes each connection after its current request,
            so that clients move on to another instance. 0 stops at once.
          '';
        };
        applyTimeoutSeconds = mkOption {
          type = types.ints.positive;
          default = defaultApplyTimeout;
          description = "Seconds that a start or a reload waits for Envoy to apply each kind of resources, as clusters and listeners, which warm before they serve.";
        };
        startupTimeoutSeconds = mkOption {
          type = types.ints.positive;
          default = defaultStartupTimeout;
          description = "Seconds that a new Envoy has to serve, with the resources that it fetches first. One that takes longer is stopped, and the previous one goes on.";
        };
        httpRedirect = {
          enable = mkOption {
            type = types.bool;
            default = false;
            defaultText = "true for an ingress: a service that imports a workload's gateway module with ingress configured";
            description = ''
              Whether Envoy answers plain HTTP on `port` with a redirect to HTTPS,
              by the listener `http` and its route table `http`, whose
              catch-all virtual host redirects. An application that serves some
              paths over HTTP adds a virtual host for its domains to that route
              table. Publish the port separately in `idr.network.links.physical.publish`.
            '';
          };
          port = mkOption {
            type = types.port;
            default = 80;
            description = "TCP port of the `http` listener.";
          };
        };
        meshClusters = mkOption {
          type = types.attrsOf (types.submodule {
            options = {
              peer = mkOption {
                type = types.strMatching "[0-9a-f]{12}";
                description = "ID of the declared mesh peer that supplies this cluster's endpoints.";
              };
              port = mkOption {
                type = types.ints.between 1 65535;
                description = "Application port Envoy connects to on each instance of the peer.";
              };
            };
          });
          default = {};
          example = {
            orders = {
              peer = "333333333333";
              port = 8080;
            };
          };
          description = ''
            Envoy clusters supplied by mesh endpoint discovery, keyed by cluster name.
            The supervisor publishes each peer's instance addresses, weights and
            serving state to a watched EDS file. Add other cluster settings in
            `resources.clusters` under the same name.
          '';
        };
        caSecret = mkOption {
          type = types.nullOr top.idr-lib.types.secret;
          default = null;
          example = lib.literalExpression "config.idr.secrets.egress-ca";
          description = ''
            Secret with a long random passphrase, which
            protects the CA's key from the service's peers. With it, this
            service's instances create a CA of their own, share it through the
            mesh, and issue the certificates that the service needs, such as
            for the TLS domains requested by workloads using this egress. Use the same passphrase on
            every instance. A changed passphrase applies by reload, also while
            some instances still have the previous one.
          '';
        };
        issued = mkOption {
          type = types.listOf types.str;
          default = [];
          internal = true;
          description = "Domains to issue certificates for with the CA of `caSecret`, as secrets named `tls:<domain>`.";
        };
        ownChains = mkOption {
          type = types.attrsOf (types.submodule {
            options = {
              serverNames = mkOption {type = types.listOf types.str;};
              connectionManager = mkOption {type = types.attrsOf types.anything;};
              listeners = mkOption {type = types.listOf types.str;};
            };
          });
          default = {};
          internal = true;
          description = "By mesh ID, the applications' `ingress.chain`, with the listeners that it applies to.";
        };
        hostPorts = mkOption {
          type = types.attrsOf (types.listOf types.bool);
          default = {};
          internal = true;
          description = "By port, the services' `egress.hosts` that this egress serves at its listener `egress-<port>`. For each service, also whether it distinguishes its hosts there by the TLS server name.";
        };
        signer = {
          cluster = mkOption {
            type = types.str;
            default = signerCluster;
            readOnly = true;
            internal = true;
            description = "Name of the signer's cluster, for an on-demand certificate selector's gRPC config source.";
          };
          enable = mkOption {
            type = types.bool;
            default = false;
            internal = true;
            description = ''
              Whether Envoy has the static cluster `${signerCluster}` of the
              supervisor's certificate signer, which answers delta SDS requests
              with a certificate for each name that Envoy asks for.
            '';
          };
          issue = mkOption {
            type = types.bool;
            default = false;
            internal = true;
            description = ''
              Whether the signer issues certificates, with an intermediate CA
              that the CA of `caSecret` issues for it each day.
            '';
          };
          maxNames = mkOption {
            type = types.ints.positive;
            default = 1024;
            internal = true;
            description = ''
              Names the signer shares among clients, with at least one per client.
            '';
          };
          clients = mkOption {
            type = types.listOf types.str;
            default = [];
            internal = true;
            description = "Mesh IDs of clients that use on-demand certificate signing.";
          };
        };
        optionalIngressListeners = mkOption {
          type = types.listOf types.str;
          default = [];
          internal = true;
          description = "Ingress listeners that a shared egress can omit when they have neither a published port nor a client source.";
        };
        sources = mkOption {
          type = types.attrsOf (types.submodule {
            options = {
              range = mkOption {type = types.attrsOf types.anything;};
              coraza = mkOption {
                type = contributedPolicy;
                default = null;
              };
              corazaRoutes = contributedRoutes;
              listeners = mkOption {
                type = types.listOf types.str;
                default = [];
              };
              chains = mkOption {
                type = types.listOf types.str;
                default = [];
              };
              boundListeners = mkOption {
                type = types.listOf types.str;
                default = [];
              };
            };
          });
          default = {};
          internal = true;
          description = ''
            By mesh ID, the source range of an application that this egress
            serves, the mesh-only listener names it uses, the internal
            listeners whose every connection is its, and its filter chains
            without sources, as the JSON list `[listener, chain]`.
            Those chains match the application's source range. Other chains
            on a mesh-only egress listener must set `direct_source_prefix_ranges`.
          '';
        };
        resources = mkOption {
          default = {};
          description = ''
            Resources that Envoy loads from files and updates without a new
            process, in Envoy's formats for listeners, clusters, route tables
            and secrets. They are not part of the bootstrap. A connection
            manager's `rds.route_config_name` and a TLS context's secret names
            refer to them.
          '';
          type = types.submodule {
            options = lib.genAttrs ["listeners" "clusters" "routes" "secrets"] (kind:
              mkOption {
                type = jsonList;
                default = [];
                description = "Envoy ${kind}, merged by name.";
              });
          };
        };
      };
    };
  };

  # The daily renewal timer needs idr's systemd NixOS module, which other
  # Envoys do without.
  config = lib.mkMerge [
    # A listener for each port of the services' egress hosts, which reads
    # the TLS server name only where a service tells hosts apart by it: a
    # protocol whose server speaks first would wait for it.
    (let
      generated = map (port: "egress-${port}") (lib.attrNames cfg.hostPorts);
      clashes = lib.filter (listener: let
        socket = listener.address.socket_address or {};
      in
        !(lib.elem (listener.name or null) generated)
        && lib.toLower (socket.protocol or "tcp") == "tcp"
        && cfg.hostPorts ? ${toString (socket.port_value or "")})
      cfg.resources.listeners;
    in {
      assertions = [
        {
          assertion = clashes == [];
          message = "idr.envoy: the listeners ${lib.concatMapStringsSep ", " (listener: listener.name or "?") clashes} take ports that egress hosts of the services need; give those hosts an egress of their own.";
        }
      ];
      idr.envoy.resources.listeners = lib.mapAttrsToList (port: serverNames:
        {
          name = "egress-${port}";
          address.socket_address = {
            address = "::";
            port_value = lib.toInt port;
          };
        }
        // lib.optionalAttrs (lib.any lib.id serverNames) {
          listener_filters = [
            {
              name = "envoy.filters.listener.tls_inspector";
              typed_config."@type" = "type.googleapis.com/envoy.extensions.filters.listener.tls_inspector.v3.TlsInspector";
            }
          ];
        })
      cfg.hostPorts;
    })
    (lib.optionalAttrs (options ? systemd.timers) {
      systemd.timers =
        lib.optionalAttrs (cfg.caSecret != null) {
          certificates = {
            wantedBy = ["timers.target"];
            timerConfig = {
              OnCalendar = "daily";
              RandomizedDelaySec = "1h";
            };
          };
        }
        // lib.optionalAttrs writeMetrics {
          metrics = {
            wantedBy = ["timers.target"];
            timerConfig = {
              OnActiveSec = "15s";
              OnUnitActiveSec = "15s";
              AccuracySec = "1s";
            };
          };
        };
    })
    {
      idr.coraza.policies = inspected.policies;
      assertions = inspected.assertions;
    }
    {
      assertions = [
        {
          assertion = config.idr.mesh.enable || (cfg.meshClusters == {} && !cfg.meshTls.enable && cfg.caSecret == null);
          message = "idr.envoy.meshClusters, idr.envoy.meshTls.enable and idr.envoy.caSecret require idr.mesh.id and idr.mesh.enable = true.";
        }
        {
          assertion = lib.all (target: config.idr.mesh.peers ? ${target.peer}) (lib.attrValues cfg.meshClusters);
          message = "Each idr.envoy.meshClusters peer must be declared in idr.mesh.peers.";
        }
        {
          assertion = lib.all (argument: !lib.hasInfix "\n" argument) cfg.args;
          message = "idr.envoy.args must not contain newlines.";
        }
        {
          # Envoy reads both spellings, idr only snake_case.
          assertion = camelFields == [];
          message = "idr.envoy: write these fields in snake_case, as Envoy's documentation does: ${lib.concatStringsSep ", " camelFields}";
        }
        {
          # A new Envoy takes over a static listener's socket, with socket
          # options that its configuration no longer sets; one of resources
          # gets a new socket for them.
          assertion = (bootstrap.static_resources.listeners or []) == [];
          message = "idr.envoy: put listeners in idr.envoy.resources.listeners, not in static_resources.listeners.";
        }
        {
          assertion = !(bootstrap ? dynamic_resources.lds_config || bootstrap ? dynamic_resources.cds_config);
          message = "idr.envoy loads listeners and clusters from idr.envoy.resources; do not set dynamic_resources.lds_config or cds_config.";
        }
        {
          # Starts and reloads read these to see what Envoy applied, as the
          # supervisor requests them: Envoy matches the path with its query. An
          # empty list allows every path; a regular expression is taken to allow
          # them.
          assertion = let
            allows = request: matcher: let
              fold = text:
                if matcher.ignore_case or false
                then lib.toLower text
                else text;
            in
              matcher ? safe_regex
              || (matcher ? exact && fold matcher.exact == fold request)
              || (matcher ? prefix && lib.hasPrefix (fold matcher.prefix) (fold request))
              || (matcher ? suffix && lib.hasSuffix (fold matcher.suffix) (fold request))
              || (matcher ? contains && lib.hasInfix (fold matcher.contains) (fold request));
          in
            (bootstrap.admin.allow_paths or [])
            == []
            || lib.all (request: lib.any (allows request) bootstrap.admin.allow_paths)
            (["/server_info" "/stats?format=json&filter=(version_text|update_rejected|listener_create_failure|warming_clusters|total_listeners_warming)$" "/config_dump"] ++ lib.optional (cfg.drainOnStop > 0) "/healthcheck/fail" ++ lib.optional collecting "/stats/prometheus");
          message = "idr.envoy.admin.allow_paths must allow /server_info, /config_dump, /stats with a query, as {prefix = \"/stats\";} does, unless drainOnStop is 0, /healthcheck/fail, and on a machine that collects telemetry, /stats/prometheus.";
        }
        {
          # Deployments tell each route table's and secret's state apart by
          # the name that Envoy's statistics give it.
          assertion = statCollisions == [];
          message = "idr.envoy: these route tables or secrets have the same name in Envoy's statistics, which writes `:` as `_`: ${lib.concatMapStringsSep "; " (lib.concatStringsSep ", ") statCollisions}";
        }
        {
          assertion = unguarded == [];
          message = "idr.envoy: these route tables turn on HTTP filters that a connection manager serving them lacks, which Envoy then skips. Add the filters to its http_filters, and to the filters of each of its upgrade_configs, or remove their typed_per_filter_config:\n${lib.concatStringsSep "\n" unguarded}";
        }
        {
          assertion = missingChains == [];
          message = "idr.envoy: these listeners' filter chain matchers lead to filter chains that they lack:\n${lib.concatStringsSep "\n" missingChains}";
        }
        {
          assertion = publishedEgress == [];
          message = "idr.envoy: egress listeners must be mesh-only. Published listeners: ${lib.concatMapStringsSep ", " (listener: listener.name or "unnamed") publishedEgress}.";
        }
        {
          assertion = unshared == [];
          message = "idr.envoy: on this egress, a matcher picks each listener's filter chain by its sources first, which these listeners do not allow:\n${lib.concatStringsSep "\n" unshared}";
        }
        {
          assertion = unmadeChains == [];
          message = "idr.envoy: the ingress.chain of these services needs a listener that picks chains by server name, where all their names lead to one chain with an HTTP connection manager:\n${lib.concatStringsSep "\n" unmadeChains}";
        }
        {
          assertion = repeatedDomains == [];
          message = "idr.envoy: each domain must lead to one filter chain, but these lead to several:\n${lib.concatStringsSep "\n" repeatedDomains}";
        }
        {
          assertion = (cfg.issued == [] && !cfg.signer.issue) || cfg.caSecret != null;
          message = "idr.envoy issues certificates, such as for egress TLS domains or forward proxy grants with tls, only with idr.envoy.caSecret.";
        }
        {
          assertion = cfg.caSecret == null || config.idr.mesh.tls.caSecret == null;
          message = "idr.envoy.caSecret and idr.mesh.tls.caSecret both keep the service's shared CA; use one of them.";
        }
        {
          assertion = cfg.caSecret == null || config.idr.mesh.reloadOnShared;
          message = "idr.envoy.caSecret needs idr.mesh.reloadOnShared, so that Envoy issues certificates again when the shared CA changes.";
        }
        {
          assertion = cfg.caSecret == null || options ? systemd.timers;
          message = "idr.envoy.caSecret needs idr's systemd NixOS module, for the daily renewal of its certificates.";
        }
        {
          assertion = !writeMetrics || options ? systemd.timers;
          message = "idr.envoy on a machine that collects telemetry needs idr's systemd NixOS module, for the timer that writes Envoy's statistics.";
        }
      ];

      # Each issued certificate and its key in one file, which root writes and
      # renews in place. The instances share the CA as the value ca.
      # Without a CA, the assertion above tells why none is issued.
      idr.envoy.resources.secrets = lib.mkIf (cfg.caSecret != null) (
        map (domain: let
          file = cfg.caSecret // {path = issuedFile domain;};
        in {
          name = "tls:${domain}";
          tls_certificate = {
            certificate_chain = file;
            private_key = file;
          };
        })
        domains
      );
      idr.mesh.shared = lib.mkIf (cfg.caSecret != null) ["ca"];
      idr.secrets-used = references ++ lib.optional (cfg.caSecret != null) cfg.caSecret;

      # Envoy subscribes to the signer only through a static cluster. The
      # supervisor serves it while Envoy runs, also before it issues anything.
      idr.envoy.static_resources.clusters = lib.mkIf cfg.signer.enable [
        {
          name = signerCluster;
          type = "STATIC";
          connect_timeout = "1s";
          # Envoy opens a stream for each name, which the signer keeps
          # within maxNames, beside those that it is dropping.
          circuit_breakers.thresholds = [{max_requests = 2 * signerMaxNames + 64;}];
          typed_extension_protocol_options."envoy.extensions.upstreams.http.v3.HttpProtocolOptions" = {
            "@type" = "type.googleapis.com/envoy.extensions.upstreams.http.v3.HttpProtocolOptions";
            explicit_http_config.http2_protocol_options = {};
          };
          load_assignment = {
            cluster_name = signerCluster;
            endpoints = [{lb_endpoints = [{endpoint.address.pipe.path = signerSocket;}];}];
          };
        }
      ];

      # Plain HTTP is redirected to HTTPS, except for domains that have a
      # virtual host of their own in the http route table.
      idr.envoy.resources.listeners = lib.mkIf cfg.httpRedirect.enable [
        {
          name = "http";
          address.socket_address = {
            address = "::";
            port_value = cfg.httpRedirect.port;
            ipv4_compat = true;
          };
          per_connection_buffer_limit_bytes = 32768;
          filter_chains = [
            {
              filters = [
                {
                  name = "envoy.filters.network.http_connection_manager";
                  typed_config = {
                    "@type" = "type.googleapis.com/envoy.extensions.filters.network.http_connection_manager.v3.HttpConnectionManager";
                    stat_prefix = "http";
                    use_remote_address = true;
                    # A port other than 80 stays out of redirects and host matching.
                    strip_matching_host_port = true;
                    # As Envoy's edge proxy best practices recommend.
                    request_headers_timeout = "10s";
                    normalize_path = true;
                    merge_slashes = true;
                    path_with_escaped_slashes_action = "UNESCAPE_AND_REDIRECT";
                    common_http_protocol_options.headers_with_underscores_action = "REJECT_REQUEST";
                    rds.route_config_name = "http";
                    http_filters = [
                      {
                        name = "envoy.filters.http.router";
                        typed_config."@type" = "type.googleapis.com/envoy.extensions.filters.http.router.v3.Router";
                      }
                    ];
                  };
                }
              ];
            }
          ];
        }
      ];
      idr.envoy.resources.routes = lib.mkIf cfg.httpRedirect.enable [
        {
          name = "http";
          virtual_hosts = [
            {
              name = "https-redirect";
              domains = ["*"];
              routes = [
                {
                  match.prefix = "/";
                  redirect.https_redirect = true;
                }
              ];
            }
          ];
        }
      ];

      # These helpers control the host service manager or enter the workload namespace.
      idr.preset.units.certificates.enable = false;
      idr.preset.units.metrics.enable = false;
      # Certificates are renewed daily by a reload. The mesh reloads Envoy when
      # the shared CA changes, to issue them again. Units are lazy attributes,
      # which mkIf cannot remove.
      systemd.services =
        lib.optionalAttrs (cfg.caSecret != null) {
          certificates = {
            description = "Renew the certificates of ${unit}";
            # Reloads a running Envoy, and never restarts one; it fails rather
            # than cancel a stop queued meanwhile.
            serviceConfig = {
              Type = "oneshot";
              ExecCondition = "${lib.getExe' systemdPackage "systemctl"} is-active --quiet ${unit}.service";
              ExecStart = "${lib.getExe' systemdPackage "systemctl"} --no-block --job-mode=fail reload ${unit}.service";
            };
          };
        }
        // lib.optionalAttrs writeMetrics {
          metrics = {
            description = "Envoy's statistics of ${unit} for the telemetry collector";
            environment.IDR_ENVOY_RUNTIME = runtime;
            serviceConfig = {
              Type = "oneshot";
              ExecStart = "${supervisor} metrics ${metricsFile} ${unit} ${
                if networkNamespace == null
                then "/proc/self/ns/net"
                else networkNamespace
              }";
              RuntimeDirectory = metricsDirectory;
              RuntimeDirectoryMode = "0700";
              # Kept between runs, which a oneshot's runtime directory is not;
              # a run while Envoy does not run removes the file. Envoy's own
              # unit does not, so that a collector that comes or goes does not
              # change it and restart Envoy.
              RuntimeDirectoryPreserve = "yes";
              # Keeps systemd's start and finish lines of every run out of the
              # service's log; the program's own output stays above the filter.
              LogLevelMax = "notice";
              SyslogLevel = "notice";
            };
          };
        };
      idr.telemetry.metrics.envoy = {
        format = "prometheus";
        tcp = metricsEndpoint;
        file = lib.mkIf (metricsEndpoint == null) metricsFile;
      };
      # Starts and reloads wait until Envoy has applied the configuration,
      # which its admin interface tells.
      idr.envoy.admin.address = lib.mkDefault {pipe.path = "${runtime}/admin";};
      # Envoy's default resolver stops asking the mesh's resolver once that
      # refuses another domain; the system's resolver keeps asking it. Without
      # num_retries, Envoy repeats a temporary failure at once and endlessly,
      # and a cluster with such a name never finishes warming.
      idr.envoy.typed_dns_resolver_config = lib.mkDefault {
        name = "envoy.network.dns_resolver.getaddrinfo";
        typed_config = {
          "@type" = "type.googleapis.com/envoy.extensions.network.dns_resolver.getaddrinfo.v3.GetAddrInfoDnsResolverConfig";
          num_retries = 3;
        };
      };
      # Envoy needs a node identity to load dynamic resources.
      idr.envoy.node = {
        id = lib.mkDefault unit;
        cluster = lib.mkDefault unit;
      };
      idr.envoy.resources.clusters = lib.mapAttrsToList meshCluster cfg.meshClusters;

      configData =
        lib.mapAttrs (_: source: {inherit source;}) stored
        // {
          "generation".text = "${directory}\n";
        };

      # A deployment reloads Envoy itself when a SOPS secret it uses changes,
      # and so fails when Envoy refuses the secret.
      idr.secrets-reloads = targets;

      # Each Envoy on a machine needs its own base ID for hot restarts: 28 bits
      # of the unit's name make two the same practically never.
      process.argv = [
        supervisor
        "run"
        startDirectory
        (toString (lib.fromHexString (builtins.substring 0 7 (builtins.hashString "sha256" unit))))
      ];

      # NixOS reloads a changed ExecReload or reload trigger, and restarts the
      # unit for startup changes such as its sandbox. Each reload names its
      # immutable configuration directly; all startup commands use the pin.
      systemd.service = let
        # Root issues certificates, then reads the secrets for Envoy's user.
        rootSteps = generation: [
          "+${generation}/ca-helper certificates ${generation}"
          "+${supervisor} secrets ${generation}"
        ];
        # Once Envoy has the certificates, root tells the mesh their CA.
        report = generation: "+${generation}/ca-helper report ${generation}";
        # Filter chains and processes that Envoy replaced serve their
        # connections with the configuration before, by default for up to 10
        # and 15 minutes.
        applied = "+${directory}/coraza-load applied --draining 15m";
      in {
        environment = {
          # Other runtime directories may join it in RUNTIME_DIRECTORY.
          IDR_ENVOY_RUNTIME = runtime;
          IDR_ENVOY_APPLY_TIMEOUT = toString cfg.applyTimeoutSeconds;
          IDR_ENVOY_STARTUP_TIMEOUT = toString cfg.startupTimeoutSeconds;
        };
        serviceConfig = {
          # Allow an extra apply interval per resource kind and one startup
          # interval above the normal systemd budget.
          TimeoutStartSec =
            90
            + 4 * lib.max 0 (cfg.applyTimeoutSeconds - defaultApplyTimeout)
            + lib.max 0 (cfg.startupTimeoutSeconds - defaultStartupTimeout);
          RuntimeDirectory = runtimeDirectory;
          RuntimeDirectoryMode = "0700";
          ExecStartPre =
            [
              "+${supervisor} pin ${config.configData.generation.path} ${startDirectory}"
              "+${startDirectory}/coraza-load start"
            ]
            ++ rootSteps startDirectory
            ++ ["${supervisor} prepare ${startDirectory}"];
          ExecStartPost = ["${supervisor} started" (report startDirectory)];
          ExecReload = ["+${directory}/coraza-load reload"] ++ rootSteps directory ++ ["${supervisor} reload ${directory}" (report directory) applied];
          ExecStop = lib.mkIf (cfg.drainOnStop > 0) "${supervisor} stop ${toString cfg.drainOnStop}";
          ExecStopPost = "-+${lib.getExe' pkgs.coreutils "rm"} --force ${startDirectory}";
          TimeoutStopSec = lib.max 90 (cfg.drainOnStop + 30);
          MemoryDenyWriteExecute = false;
          RestrictAddressFamilies = ["AF_UNIX" "AF_INET" "AF_INET6" "AF_NETLINK"];
          AmbientCapabilities = ["CAP_NET_BIND_SERVICE"];
        };
      };
    }
  ];
}
