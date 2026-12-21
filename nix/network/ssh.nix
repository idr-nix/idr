# SSH goes to the first jump host when present. A DNS name grants a
# transparent TCP proxy to that name, never a route to every address.
{
  lib,
  top,
}: targets: let
  option = flag: key: args: let
    get = remaining:
      if remaining == []
      then null
      else let
        arg = lib.head remaining;
        rest = lib.tail remaining;
        separate = lib.elem arg ["-o" "-F" "-i" "-p" "-J" "-l"] && rest != [];
        value =
          if separate
          then arg + lib.head rest
          else arg;
        named = builtins.match "-o([^=[:space:]]+)[=[:space:]]+(.+)" value;
      in
        if flag != null && lib.hasPrefix flag value
        then lib.removePrefix flag value
        else if named != null && lib.toLower (lib.head named) == key
        then lib.last named
        else
          get (
            if separate
            then lib.tail rest
            else rest
          );
  in
    get args;
  endpoint = {
    host,
    port,
    sshOpts,
  }: let
    jump = option "-J" "proxyjump" sshOpts;
    hostname = option null "hostname" sshOpts;
    override = option "-p" "port" sshOpts;
    first = lib.last (lib.splitString "@" (lib.head (lib.splitString "," jump)));
    parts = builtins.match "([[][^]]+[]]|[^:]+)(:([0-9]+))?" (lib.removePrefix "ssh://" first);
  in
    if jump != null && lib.toLower jump != "none"
    then {
      host =
        if parts == null
        then throw "Invalid SSH jump host: ${first}"
        else lib.removeSuffix "]" (lib.removePrefix "[" (lib.head parts));
      port =
        if lib.last parts == null
        then 22
        else lib.toIntBase10 (lib.last parts);
    }
    else {
      host =
        if hostname == null
        then host
        else hostname;
      port =
        if override == null
        then port
        else lib.toIntBase10 override;
    };
  named = f: entries: lib.listToAttrs (map (e: lib.nameValuePair "ssh-${e.host}-${toString e.port}" (f e)) entries);
  endpoints = lib.partition (e: top.idr-lib.isIPv4 e.host || top.idr-lib.isIPv6 e.host) (lib.unique (map endpoint targets));
in {
  routes = top.idr-lib.uplinkRoutes (named (e: {
      proto = "tcp";
      inherit (e) port;
      destinations = [e.host];
    })
    endpoints.right);
  proxies = named lib.id endpoints.wrong;
}
