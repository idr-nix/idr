# Leave parsing the server options to Chrony. Only destinations used for
# routing and the need for DNS must be known while evaluating the machine.
{
  lib,
  top,
  cfg,
}: let
  inherit (top.idr-lib) isIPv4 isIPv6;
  parse = entry: let
    words = lib.filter lib.isString (builtins.split "[ \t]+" (lib.trim entry));
    host = lib.head words;
    options = map lib.toLower (lib.tail words);
    nts = lib.elem "nts" options;
    port = name: default: let
      values = lib.filter (i: builtins.elemAt options i == name) (lib.genList (i: i) (lib.length options));
    in
      if values == []
      then default
      else lib.toInt (lib.elemAt (options ++ [""]) ((lib.last values) + 1));
    dns = !(isIPv4 host || isIPv6 host);
  in
    assert lib.assertMsg (host != "") "Empty idr.time.servers entry."; {
      inherit dns host;
      line =
        lib.concatStringsSep " " (["server" host "iburst" "maxunreach 0"]
          ++ lib.optional (nts || lib.elem "key" options) "trust"
          ++ lib.optional nts "maxntsretry 10"
          ++ lib.tail words)
        + "\n";
      routes =
        [
          {
            proto = "udp";
            port = port "port" 123;
            destination =
              if dns
              then null
              else host;
          }
        ]
        ++ lib.optional nts {
          proto = "tcp";
          port = port "ntsport" 4460;
          destination =
            if dns
            then null
            else host;
        };
    };
  parsed = map parse cfg.servers;
  routes =
    lib.concatMap (s: s.routes) parsed
    ++ lib.optional cfg.uplink {
      proto = "udp";
      port = 123;
      destination = null;
    };
in {
  dns = lib.any (s: s.dns) parsed;
  names = map (s: s.host) parsed;
  sources = lib.concatMapStrings (s: s.line) parsed;
  routes = lib.mapAttrs (_: entries: let
    destinations = lib.unique (map (e: e.destination) entries);
  in
    {inherit (lib.head entries) proto port;} // lib.optionalAttrs (!(lib.elem null destinations)) {inherit destinations;})
  (lib.groupBy (r: "time-${r.proto}-${toString r.port}") routes);
}
