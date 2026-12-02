{lib}: let
  # A relative kernel timeout covers a backward wall-clock adjustment. The
  # absolute deadline also fences a grant that was delayed in userspace.
  gate = ''
    set permit { type nf_proto; flags timeout; }
    chain deadline {}
    chain owner {
      jump deadline
      meta nfproto @permit return
      counter drop
    }
  '';
  chain = hook: rules: ''
    chain ${hook} {
      type filter hook ${hook} priority -210; policy accept;
      ${lib.concatStringsSep "\n" rules}
    }
  '';
  # Only IKE and ESP between the declared endpoints belong to the gateway.
  outer = local: peers: direction: let
    inbound = direction == "input";
    select = addresses: "{ ${lib.concatStringsSep ", " addresses} }";
    family = ipv6: let
      ofFamily = lib.filter (address: lib.hasInfix ":" address == ipv6);
      remotes = ofFamily peers;
      locals = ofFamily local;
      ip =
        if ipv6
        then "ip6"
        else "ip";
      pair =
        "${ip} ${
          if inbound
          then "saddr"
          else "daddr"
        } ${select remotes}"
        + lib.optionalString (locals != []) " ${ip} ${
          if inbound
          then "daddr"
          else "saddr"
        } ${select locals}";
    in
      lib.optionals (remotes != [] && (local == [] || locals != [])) [
        "${pair} udp ${
          if inbound
          then "dport"
          else "sport"
        } { 500, 4500 } jump owner"
        "${pair} meta l4proto esp jump owner"
      ];
  in
    chain direction (family false ++ family true);
in {
  workload =
    gate
    + chain "input" [''iifname != "lo" jump owner'']
    + chain "output" [''oifname != "lo" jump owner'']
    + chain "forward" ["jump owner"];
  host = local: peers: gate + outer local peers "input" + outer local peers "output";
  hostTable = name: "idr_singleton_${builtins.substring 0 16 (builtins.hashString "sha256" name)}";
}
