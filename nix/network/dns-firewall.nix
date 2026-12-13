# CoreDNS chooses a view from the source address. Validate that address
# before conntrack, even on a link whose other end is privileged.
{
  lib,
  profiles,
  serverAddress,
}: let
  rule = side: d: let
    client = side == "client";
    dir =
      if client
      then "oifname"
      else "iifname";
    dev =
      if client
      then "idr-dns"
      else d.interface;
  in ''${dir} "${dev}" ip6 saddr ${d.clientAddress} ip6 daddr ${serverAddress} meta l4proto { tcp, udp } th dport 53'';
  reply = side: d: let
    client = side == "client";
    dir =
      if client
      then "iifname"
      else "oifname";
    dev =
      if client
      then "idr-dns"
      else d.interface;
  in ''${dir} "${dev}" ip6 saddr ${serverAddress} ip6 daddr ${d.clientAddress} meta l4proto { tcp, udp } th sport 53'';
  server = f: condition: lib.concatMapStringsSep "\n" (d: "${f "server" d} ${condition} accept") (lib.attrValues profiles);
  table = body: {
    familyName = "inet";
    name = "idr_network_dns";
    inherit body;
  };
in {
  server = table ''
    chain prerouting {
      type filter hook prerouting priority raw; policy drop;
      iifname "lo" ip daddr 127.0.0.0/8 accept
      iifname "lo" ip6 daddr ::1 accept
      ${server rule ""}
    }
    chain raw_output {
      type filter hook output priority raw; policy drop;
      oifname "lo" ip daddr 127.0.0.0/8 accept
      oifname "lo" ip6 daddr ::1 accept
      ${server reply ""}
    }
    chain input {
      type filter hook input priority filter; policy drop;
      iifname "lo" accept
      ${server rule "ct direction original ct state { new, established }"}
    }
    chain output {
      type filter hook output priority filter; policy drop;
      oifname "lo" accept
      ${server reply "ct direction reply ct state established"}
    }
    chain forward { type filter hook forward priority filter; policy drop; }
  '';
  client = d:
    table ''
      chain prerouting {
        type filter hook prerouting priority raw; policy accept;
        ${reply "client" d} accept
        iifname "idr-dns" drop
      }
      chain raw_output {
        type filter hook output priority raw; policy accept;
        ${rule "client" d} accept
        # A delegate can still issue queries while its veth is being replaced.
        ip6 daddr ${serverAddress} drop
        oifname "idr-dns" drop
      }
      chain input {
        type filter hook input priority filter; policy accept;
        ${reply "client" d} ct direction reply ct state established accept
        iifname "idr-dns" drop
      }
      chain output {
        type filter hook output priority filter; policy accept;
        ${rule "client" d} ct direction original ct state { new, established } accept
        oifname "idr-dns" drop
      }
      chain forward {
        type filter hook forward priority filter; policy accept;
        iifname "idr-dns" drop
        oifname "idr-dns" drop
      }
    '';
}
