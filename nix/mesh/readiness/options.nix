lib: let
  inherit (lib) mkOption types;
  # IP literals have no brackets here. The HTTP and gRPC helpers add them
  # around IPv6 hosts when they form an authority.
  host = mkOption {
    type = types.strMatching "[a-zA-Z0-9_:][a-zA-Z0-9_.:%-]*";
    default = "::1";
    description = "Host of this instance's listener, or `mesh` for the IPv6 address on its own idr-mesh interface.";
  };
  port = mkOption {
    type = types.port;
    description = "Port on which the instance answers.";
  };
  protocol = description: options:
    mkOption {
      type = types.nullOr (types.submodule {inherit options;});
      default = null;
      inherit description;
    };
  positive = default: description:
    mkOption {
      type = types.ints.positive;
      inherit default description;
    };
  check = types.submodule {
    options = {
      exec = mkOption {
        type = types.nullOr (types.addCheck (types.listOf (types.coercedTo types.path (path: "${path}") types.str)) (argv: argv != [] && builtins.head argv != ""));
        default = null;
        description = "Program and arguments to run in the workload's own service environment. Exit zero when this instance can accept work.";
      };
      http = protocol "GET this instance's HTTP endpoint and compare its status, without following redirects." {
        inherit host port;
        path = mkOption {
          type = types.strMatching "/[^[:cntrl:]]*";
          default = "/";
          description = "Request path, including any query.";
        };
        status = mkOption {
          type = types.ints.between 100 599;
          default = 200;
          description = "Expected response status.";
        };
        tls = mkOption {
          type = types.bool;
          default = false;
          description = "Use HTTPS with the workload's trusted certificates.";
        };
      };
      tcp = protocol "Try to establish a TCP connection to this instance." {inherit host port;};
      grpc = protocol "Ask this instance's gRPC health service for SERVING." {
        inherit host port;
        service = mkOption {
          type = types.str;
          default = "";
          description = "gRPC service to check. An empty name requests overall health.";
        };
      };
      dns = protocol "Ask this instance's DNS server for a record and require a matching answer." {
        inherit host;
        port = port // {default = 53;};
        name = mkOption {
          type = types.strMatching "[a-zA-Z0-9_.][a-zA-Z0-9_.-]*";
          description = "DNS name to look up.";
        };
        type = mkOption {
          type = types.strMatching "[A-Z][A-Z0-9]*";
          default = "AAAA";
          description = "DNS record type required in the answer section.";
        };
      };
      intervalSeconds = positive 5 "Seconds to wait after each probe before the next one.";
      timeoutSeconds = positive 2 "Seconds a probe can run before it fails.";
      successThreshold = positive 2 "Consecutive successful probes required to become ready.";
      failureThreshold = positive 3 "Consecutive failed probes required to become unready.";
      required = mkOption {
        type = types.bool;
        default = true;
        description = "Whether this check must pass for the instance to serve new work.";
      };
    };
  };
in
  mkOption {
    type = types.attrsOf check;
    default = {};
    description = "Local readiness checks by name. Set exactly one of exec, http, tcp, grpc, or dns for each check. Results are scoped to the current systemd invocation.";
    example.http.http = {
      port = 8080;
      path = "/ready";
    };
  }
