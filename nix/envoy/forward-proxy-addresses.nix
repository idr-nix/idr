{
  lib,
  blockedDestinations,
}: let
  # Special-purpose IPv4 ranges, multicast and Azure's platform address.
  blockedIPv4 = [
    "0.0.0.0/8"
    "10.0.0.0/8"
    "100.64.0.0/10"
    "127.0.0.0/8"
    "168.63.129.16"
    "169.254.0.0/16"
    "172.16.0.0/12"
    "192.0.0.0/24"
    "192.0.2.0/24"
    "192.88.99.0/24"
    "192.168.0.0/16"
    "198.18.0.0/15"
    "198.51.100.0/24"
    "203.0.113.0/24"
    "224.0.0.0/3"
  ];
  blockedIPv6 = [
    # The complement of 2000::/3, including IPv4-mapped addresses.
    "::/3"
    "4000::/2"
    "8000::/1"
    # Special-purpose ranges within global unicast.
    "2001::/23"
    "2001:db8::/32"
    "2002::/16"
    "3fff::/20"
  ];
  # Four octets of 0-255, without leading zeros.
  validIPv4 = address:
    builtins.match
    "((25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])[.]){3}(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])"
    address
    != null;
  # lib.network.ipv6.fromString throws on malformed addresses, but only once
  # its lazy result is forced.
  validIPv6 = address: (builtins.tryEval (builtins.deepSeq (lib.network.ipv6.fromString address) true)).success;
  validAddress = address:
    if lib.hasInfix ":" address
    then validIPv6 address
    else validIPv4 address;
  cidr = destination: let
    parts = builtins.match "([0-9a-fA-F:.]+)(/([0-9]{1,3}))?" destination;
    address = lib.elemAt parts 0;
    specified = lib.elemAt parts 2;
    width =
      if lib.hasInfix ":" address
      then 128
      else 32;
    prefix =
      if specified == null
      then width
      else lib.toIntBase10 specified;
  in
    assert lib.assertMsg (parts != null && prefix <= width && validAddress address) "Invalid forward proxy address or CIDR ${destination}."; {
      address_prefix = address;
      prefix_len = prefix;
    };
in {
  ranges = map cidr (lib.unique (blockedIPv4 ++ blockedIPv6 ++ blockedDestinations));
}
