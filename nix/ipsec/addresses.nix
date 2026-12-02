# Host addresses and aligned CIDRs used by the IPsec gateway's routes and selectors.
{lib}: let
  ipv4Parts = addr: let
    parts = lib.splitString "." addr;
    valid = part: builtins.match "0|[1-9][0-9]{0,2}" part != null && lib.toInt part < 256;
  in
    if builtins.length parts == 4 && lib.all valid parts
    then map lib.toInt parts
    else throw "Invalid IPsec IPv4 address ${addr}";

  ipv6 = addr: let
    groups = lib.splitString ":" addr;
    last = lib.last groups;
    # The nixpkgs parser accepts hexadecimal groups. Convert the optional
    # final dotted-quad in an IPv6 literal to its two hexadecimal groups.
    bytes = ipv4Parts last;
    group = i: lib.toHexString (256 * builtins.elemAt bytes i + builtins.elemAt bytes (i + 1));
    pieces =
      if lib.hasInfix "." last
      then lib.init groups ++ [(group 0) (group 2)]
      else groups;
  in
    if lib.all (part: builtins.match "[A-Fa-f0-9]{0,4}" part != null) pieces
    then (lib.network.ipv6.fromString (lib.concatStringsSep ":" pieces)).address
    else throw "Invalid IPsec IPv6 address ${addr}";

  normalized = addr:
    if lib.hasInfix ":" addr
    then ipv6 addr
    else lib.concatMapStringsSep "." toString (ipv4Parts addr);

  # Compare one byte at a time; a whole IPv6 address does not fit a Nix integer.
  octets = addr:
    if lib.hasInfix ":" addr
    then
      lib.concatMap (part: let
        n = lib.fromHexString part;
      in [(builtins.div n 256) (lib.mod n 256)]) (lib.splitString ":" (ipv6 addr))
    else ipv4Parts addr;
  masked = prefix: bytes: let
    mask = index: let
      bits = lib.max 0 (lib.min 8 (prefix - 8 * index));
    in
      builtins.elemAt [0 128 192 224 240 248 252 254 255] bits;
  in
    lib.imap0 (index: value: builtins.bitAnd value (mask index)) bytes;
  render = bytes:
    if builtins.length bytes == 4
    then lib.concatMapStringsSep "." toString bytes
    else let
      group = i: 256 * builtins.elemAt bytes (2 * i) + builtins.elemAt bytes (2 * i + 1);
    in
      lib.concatStringsSep ":" (lib.genList (i: lib.toLower (lib.toHexString (group i))) 8);
  network = value: let
    parts = lib.splitString "/" value;
    bytes = octets (builtins.head parts);
    width = 8 * builtins.length bytes;
    suffix = lib.last parts;
    prefix =
      if builtins.length parts == 1
      then width
      else if builtins.length parts == 2 && builtins.match "0|[1-9][0-9]{0,2}" suffix != null
      then lib.toInt suffix
      else throw "Invalid IPsec prefix ${value}";
  in
    if prefix > width || masked prefix bytes != bytes
    then throw "Invalid or unaligned IPsec network ${value}"
    else {inherit bytes prefix;};
  contains = outer: inner: let
    a = network outer;
    b = network inner;
  in
    builtins.length a.bytes == builtins.length b.bytes && a.prefix <= b.prefix && a.bytes == masked a.prefix b.bytes;
  isAddress = value: lib.isString value && (builtins.tryEval (normalized value)).success;
in {
  inherit normalized contains;
  isUnicast = addr:
    isAddress addr
    && !(lib.any (net: contains net addr) [
      "0.0.0.0/8"
      "127.0.0.0/8"
      "169.254.0.0/16"
      "224.0.0.0/4"
      "255.255.255.255/32"
      "::/128"
      "::1/128"
      "::ffff:0:0/96"
      "fe80::/10"
      "ff00::/8"
    ]);
  bounds = value: let
    inherit (network value) bytes prefix;
    mask = masked prefix (map (_: 255) bytes);
  in {
    first = render bytes;
    last = render (lib.zipListsWith (b: m: b + (255 - m)) bytes mask);
  };
  isNetwork = value: lib.isString value && (builtins.tryEval (builtins.deepSeq (network value) true)).success;
}
