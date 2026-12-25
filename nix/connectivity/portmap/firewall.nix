# What a firewall that drops unknown input has to admit for idr-portmap.
# Connection tracking recognizes the gateway's unicast answers, but not an
# answer to multicast. nftables sets belong to one table, so the declarations
# go into the table whose input chain gets the rules.
{
  declarations = ''
    set idr_portmap_searches {
      type ipv4_addr . inet_service
      flags dynamic,timeout
      size 1024
      timeout 6s
    }
    chain idr_portmap_searches {
      type filter hook output priority filter;
      ip daddr 239.255.255.250 udp dport 1900 add @idr_portmap_searches { ip saddr . udp sport }
    }
  '';
  # Answers to a UPnP search, and the gateway's announcement that it
  # restarted or has another external address.
  inputRules = ''
    ip daddr . udp dport @idr_portmap_searches accept
    ip daddr 224.0.0.1 udp sport 5351 udp dport 5350 accept
  '';
}
