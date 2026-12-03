# Keep reply tuples from outbound UDP from taking a different listener's
# public port. Preserve the original port where possible; use an unreserved
# range when two sources compete for the same port.
{
  lib,
  owners,
  listeners,
}: let
  inherit (import ./ports.nix {inherit lib;}) portText range;
  ordered = lib.sort (a: b: a.from < b.from) (map range (
    lib.concatLists (lib.attrValues owners) ++ map (entry: entry.port) (lib.filter (entry: entry.proto == "udp") listeners)
  ));
  gaps =
    lib.foldl' (acc: reserved: {
      next = lib.max acc.next (reserved.to + 1);
      free =
        acc.free
        ++ lib.optional (acc.next < reserved.from) {
          from = acc.next;
          to = reserved.from - 1;
        };
    }) {
      next = 1;
      free = [];
    }
    ordered;
  free =
    gaps.free
    ++ lib.optional (gaps.next <= 65535) {
      from = gaps.next;
      to = 65535;
    };
  fallback =
    lib.foldl' (best: r: let
      candidate = r // {from = lib.max 1024 r.from;};
    in
      if candidate.to >= candidate.from && (best == null || candidate.to - candidate.from > best.to - best.from)
      then candidate
      else best)
    null
    free;
  rule = prefix: ports: let
    value =
      if lib.isInt ports || ports.from != ports.to
      then portText ports
      else toString ports.from;
  in "${prefix}udp sport ${value} masquerade to :${value}";
in
  lib.concatLines (
    lib.concatLists (lib.mapAttrsToList (addr:
      map (rule "${
        if lib.hasInfix ":" addr
        then "ip6"
        else "ip"
      } saddr ${addr} "))
    owners)
    ++ map (rule "") free
    ++ [
      (
        if fallback == null
        then "drop"
        else "meta l4proto udp masquerade to :${portText fallback}"
      )
    ]
  )
