{
  hiredis,
  jansson,
  kamailio,
  libjwt,
  libunistring,
}:
# nixpkgs' Kamailio with the modules for bearer tokens, their claims, SIP over
# WebSocket, and Valkey. Its verified TLS connections also check the server's
# name, which Kamailio's master branch does with the verify_server_name
# profile attribute (commit f9ef0dd); with tls_connection_match_domain, a
# verified request takes only connections of its own profile, and others any;
# and a connection that asks for a profile that is not there fails. An
# outbound TLS connection without a server name of its own sends its
# profile's as SNI. db_redis's commands that Valkey does not answer fail after
# its connection's timeout of a second, which Kamailio 6.1.3 does not limit.
# sipdump leaves out the messages that its event route drops, received and
# sent, which 6.1.3 captures anyway.
kamailio.overrideAttrs (previous: {
  modules = previous.modules ++ ["jwt" "websocket" "jansson" "db_redis" "ndb_redis"];
  buildInputs = previous.buildInputs ++ [hiredis jansson libjwt libunistring];
  patches =
    (previous.patches or [])
    ++ [
      ./kamailio-tls-server-name.patch
      ./kamailio-redis-timeout.patch
      ./kamailio-sipdump-drop.patch
      ./kamailio-topoh-ipv6.patch
      ./kamailio-file-out.patch
    ];
})
