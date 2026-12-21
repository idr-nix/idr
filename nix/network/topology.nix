{
  lib,
  config,
  services,
  enabledValues,
}: let
  cfg = config.idr.network;
  uplink =
    if cfg.physical.enable
    then "physical"
    else "root";
  resolve = name:
    if name == "physical"
    then uplink
    else name;
  names = lib.unique (["root" uplink] ++ map resolve (lib.attrNames cfg.namespaces) ++ lib.attrNames cfg.providers);
  spaces = lib.genAttrs names (name: let
    provider = cfg.providers.${name} or {};
    host = lib.elem name ["root" "physical"];
    named = lib.filterAttrs (key: _: resolve key == name) cfg.namespaces;
    members = lib.filterAttrs (_: service: service.namespace == name) services;
    parts = lib.attrValues named ++ lib.attrValues members;
    definitions = lib.concatMap (p:
      lib.mapAttrsToList (peer: settings: {
        peer = resolve peer;
        inherit settings;
      })
      p.links)
    parts;
    unique = what: values: let
      xs = lib.unique (lib.filter (v: v != null) values);
    in
      if xs == []
      then null
      else if lib.length xs == 1
      then lib.head xs
      else throw "Conflicting ${what} in network namespace ${name}.";
    together = what: sets: lib.zipAttrsWith (key: unique "${what} ${key}") sets;
    dns = values: {
      nameservers = lib.unique (lib.concatMap (d: d.nameservers) values);
      upstream = unique "DNS upstream" (map (d:
        if d.upstream == null
        then null
        else resolve d.upstream)
      values);
    };
    combined = peer: entries: let
      ends = map (e: e.settings) entries;
      rules = field: lib.unique (lib.concatMap (e: enabledValues e.${field}) ends);
      proxies = e: lib.filterAttrs (_: proxy: proxy.enable) e.proxies;
    in {
      bare = lib.any (e: e.explicitRequirement && proxies e == {}) ends;
      required = lib.any (n: lib.any (v: resolve v == peer && n.links.${v}.required) (lib.attrNames n.links)) (lib.attrValues named);
      inbound = rules "inbound";
      routes = rules "routes";
      natSources = rules "natSources";
      publish = rules "publish";
      names = lib.unique (lib.concatMap (e: e.names) ends);
      proxies = together "proxy on the link to ${peer}" (map proxies ends);
      ipv4 = lib.any (e: e.ipv4.enable) ends;
      symmetric = lib.all (e: e.symmetric) ends;
      input = lib.concatStringsSep "\n" (lib.filter (s: s != "") (map (e: e.firewall.input) ends));
      output = lib.concatStringsSep "\n" (lib.filter (s: s != "") (map (e: e.firewall.output) ends));
      channel = unique "reserved address pair to ${peer}" (map (e: e.channel) ends);
    };
    table = key: defs: {
      name = key;
      familyName = unique "table family of ${key}" (map (d: d.family) defs);
      body = lib.concatMapStringsSep "\n" (d: d.content) defs;
    };
  in {
    inherit name host members provider;
    mainTablePrefixes = lib.unique (lib.concatMap (p: p.mainTablePrefixes) parts);
    path =
      if name == "root"
      then "/run/idr-network/root"
      else if name == "physical"
      then "/run/netns/physical"
      else provider.path or "/run/idr-network/namespaces/${name}/namespace";
    public =
      if host
      then null
      else provider.public or "/run/netns/idr-${name}";
    links = lib.mapAttrs combined (lib.groupBy (d: d.peer) definitions);
    tables = lib.attrValues (lib.zipAttrsWith table (map (p: p.nftables.tables) parts));
    dns =
      (dns (map (p: p.dns) parts))
      // {
        zones = lib.zipAttrsWith (_: dns) (map (p: p.dns.zones) parts);
      };
    ipv4 = lib.any (p: p.ipv4.enable || p.ipv4.address != null) parts;
    address = family: unique "${family} addresses" (map (p: p.${family}.address) parts);
    networkd =
      cfg.namespaces.${
        name
      }.networkd or {
        networks = {};
        netdevs = {};
      };
  });
  wire = e: e.bare || e.ipv4 || e.channel != null || e.input != "" || e.output != "" || e.inbound != [] || e.publish != [] || e.names != [] || e.routes != [];
  wants4 = e:
    e.ipv4
    || lib.any (p: lib.any (s: !lib.hasInfix ":" s) p.localAddresses) e.inbound
    || lib.any (r: lib.any (s: !lib.hasInfix ":" s) r.destinations) e.routes
    || lib.any (p:
      (p.address == null || !lib.hasInfix ":" p.address) && lib.any (s: !lib.hasInfix ":" s) p.sources)
    e.publish;
  pairs = lib.unique (lib.concatLists (lib.mapAttrsToList (name: space:
    lib.mapAttrsToList (peer: _: lib.sort lib.lessThan [name peer]) (lib.filterAttrs (peer: e: wire e && spaces ? ${peer} && name != peer) space.links))
  spaces));
  empty = {
    ipv4 = false;
    inbound = [];
    publish = [];
    routes = [];
    natSources = [];
    names = [];
    channel = null;
    symmetric = true;
    input = "";
    output = "";
    required = false;
  };
  end = name: peer: spaces.${name}.links.${peer} or empty;
  pair = name: peer: let
    here = end name peer;
    there = end peer name;
    hash = builtins.hashString "sha256" (builtins.toJSON (lib.sort lib.lessThan [name peer]));
    device =
      if name == "root" && peer == "physical"
      then "idr-physical"
      else if name == "physical" && peer == "root"
      then "idr-root"
      else if peer == "root"
      then "idr-publish"
      else if peer == "physical"
      then "idr-uplink"
      else if lib.elem name ["root" "physical"]
      then "idrp${builtins.substring 0 11 hash}"
      else "idrn${builtins.substring 0 11 hash}";
  in {
    inherit (here) required inbound publish routes natSources input output symmetric channel;
    inherit device;
    ipv4 = wants4 here || wants4 there || spaces.${name}.ipv4 || spaces.${peer}.ipv4;
  };
  connected = lib.mapAttrs (name: _:
    lib.genAttrs (lib.concatMap (p:
      lib.optional (lib.elem name p) (
        if lib.head p == name
        then lib.last p
        else lib.head p
      ))
    pairs) (pair name))
  spaces;
  prefix6 = lib.network.ipv6.fromString cfg.addressing.ipv6Prefix;
  prefix4 = lib.splitString "/" cfg.addressing.ipv4Prefix;
  # Take the network bits of a segment and the remaining bits of the
  # namespace hash. No allocation order or saved state enters an address.
  fill = bits: length: segment: byte: let
    hostBits = lib.max 0 (lib.min bits (bits - (length - segment * bits)));
    radix = lib.foldl' (n: _: n * 2) 1 (lib.range 1 hostBits);
  in {
    inherit radix;
    base = byte - lib.mod byte radix;
  };
  generate = v6: name: let
    hash = builtins.hashString "sha256" name;
    width =
      if v6
      then 4
      else 2;
    parts =
      if v6
      then lib.splitString ":" prefix6.address
      else lib.splitString "." (lib.head prefix4);
    length =
      if v6
      then prefix6.prefixLength
      else lib.toInt (lib.last prefix4);
    generatePart = i: part: let
      f = fill (width * 4) length i (
        if v6
        then lib.fromHexString part
        else lib.toInt part
      );
      n = f.base + lib.mod (lib.fromHexString (builtins.substring (i * width) width hash)) f.radix;
    in
      if v6
      then lib.toLower (lib.toHexString n)
      else toString n;
  in
    lib.concatStringsSep (
      if v6
      then ":"
      else "."
    ) (lib.imap0 generatePart parts);
  addresses =
    lib.mapAttrs (name: s: let
      address = family: v6: let
        specified = s.address family;
      in
        if specified == null
        then generate v6 name
        else specified;
    in {
      ipv4 =
        if s.ipv4 || lib.any (e: e.ipv4) (lib.attrValues connected.${name})
        then address "ipv4" false
        else null;
      ipv6 = address "ipv6" true;
    })
    spaces;
in {
  inherit uplink resolve spaces connected addresses pairs;
}
