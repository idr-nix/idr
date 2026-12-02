{
  coturn,
  hiredis,
  libmysqlclient,
  libpq,
  mongoc,
}:
# nixpkgs' coturn with every user database that it supports: SQLite, as in
# nixpkgs, and Redis, PostgreSQL, MySQL and MongoDB. Two patches:
#
# - coturn-tcp-relay-port-lock.patch: a TCP relay port is also held by an
#   exclusive socket on 127.0.0.1, so that two generations of a gateway, which
#   run as one user and share the relay range, never bind the same TCP relay
#   port. SO_REUSEPORT, which coturn needs there for RFC 6062 connections,
#   would let them, and peers' connections would reach either.
# - coturn-allowed-peer-scope.patch: peers in ranges that allowed-peer-ip
#   names are relayed to even in unique-local and link-local scopes, which
#   coturn otherwise always refuses. Mesh addresses are unique-local.
coturn.overrideAttrs (previous: {
  buildInputs = previous.buildInputs ++ [hiredis libmysqlclient libpq mongoc];
  patches = (previous.patches or []) ++ [./coturn-tcp-relay-port-lock.patch ./coturn-allowed-peer-scope.patch];
})
