lib: server: let
  host = {inherit (server) domain caFile;};
  datagram = host // {inherit (server) port tlsPort;};
  access = {inherit (server) group retainFor;};
in
  {stun = datagram;}
  // lib.optionalAttrs (server.turnPassword != null) {
    turn = datagram // access // {password = server.turnPassword;};
  }
  // lib.optionalAttrs (server.natsPassword != null) {
    nats =
      host
      // access
      // {
        port = server.natsPort;
        password = server.natsPassword;
      };
  }
