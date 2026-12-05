# Types that a farm's member and its gateway share: the member's
# `farm.tunnel` reaches the gateway's options as it is.
{lib}: let
  inherit (lib) types;
in {
  # A common name's glob for tunnelled builders, with a character of its
  # own: nix-grpc-daemon gives a peer known by its SPIFFE ID alone the empty
  # common name, which `*` would match.
  tunnelName = types.strMatching "[A-Za-z0-9._*-]*[A-Za-z0-9._-][A-Za-z0-9._*-]*";
  tunnelSpiffeId = types.strMatching "spiffe://[a-z0-9._-]+/([A-Za-z0-9._-]+/)*";
}
