# People reach the primary through Envoy ingress gateways. Envoy ends their
# TLS, which libpq's direct SSL begins at once with ALPN `postgresql`, on the
# ingress's `postgresql` listener, in the filter chains of the gateway
# entry's certificates, and finds the primary by Patroni's API on each
# member, as the clients' Envoy does.
top: {
  config,
  lib,
  ...
}: let
  inherit (lib) mkOption types;
  cfg = config.idr.postgresql;
  id = config.idr.mesh.id;
  primary = import ./primary.nix {
    inherit id;
    inherit (cfg) port;
  };
  cluster = primary.name;
  typed = type: {"@type" = "type.googleapis.com/envoy.extensions.${type}";};
  # `<database> <user> <method> [options]`, split after the user.
  rule = line: builtins.match "[[:space:]]*([^[:space:]]+[[:space:]]+[^[:space:]]+)[[:space:]]+([^[:space:]].*)" line;
  gateway = name: config.idr.envoy.gateways.${name};
in {
  imports = [top.self.modules.service.envoy-gateways];

  options.idr.postgresql = {
    oauth.enable = lib.mkEnableOption ''
      logins with OAuth 2 access tokens, which `pg_oauth_validator` checks:
      the module adds it to `package` and to `oauth_validator_libraries`. Its
      own parameters go in `settings`, its rules in `gateways.<name>.hba`
    '';
    gateways = mkOption {
      type = types.attrsOf (types.submodule {
        options.hba = mkOption {
          type = types.listOf types.str;
          example = [''shop analysts,support oauth issuer="https://auth.example.com" scope="openid groups" validator=pg_oauth_validator delegate_ident_mapping=1''];
          description = ''
            Rules for the connections through the gateway, as lines of
            pg_hba.conf without their type and address, `<database> <user>
            <method> [options]`: the module adds `host` and the gateway's mesh
            range.
          '';
        };
      });
      default = {};
      description = ''
        Ingress gateways of `idr.envoy.gateways`, by their names there, that
        lead people to the cluster's primary: each name of the entry's
        `ingress.certificates`, by libpq's `sslnegotiation=direct`, on the
        ingress's `postgresql` listener.
      '';
    };
  };

  config = {
    assertions = lib.concatLists (lib.mapAttrsToList (name: entry:
      [
        {
          assertion = config.idr.envoy.gateways ? ${name};
          message = "idr.postgresql.gateways.${name} of service ${config.systemd.unitName} has no entry in idr.envoy.gateways.";
        }
      ]
      ++ map (line: {
        assertion = rule line != null;
        message = "idr.postgresql.gateways.${name}.hba of service ${config.systemd.unitName}: `${line}` is not `<database> <user> <method> [options]`.";
      })
      entry.hba
      # PostgreSQL refuses the whole file otherwise, at its next start.
      ++ map (line: {
        assertion = cfg.oauth.enable || cfg.settings ? oauth_validator_libraries;
        message = "idr.postgresql.gateways.${name}.hba of service ${config.systemd.unitName}: `${line}` logs in by OAuth, which needs idr.postgresql.oauth.enable or oauth_validator_libraries in settings.";
      }) (lib.filter (line: rule line != null && builtins.match "oauth([[:space:]].*)?" (lib.elemAt (rule line) 1) != null) entry.hba))
    cfg.gateways);

    idr.postgresql.settings = lib.mkIf cfg.oauth.enable {
      oauth_validator_libraries = lib.mkDefault "pg_oauth_validator";
    };

    idr.postgresql.patroni.settings.postgresql.pg_hba = lib.concatLists (lib.mapAttrsToList (name: entry: let
      range = top.idr-lib.meshRange {
        ipv6Prefix = config.idr.mesh.ipv6Prefix;
        inherit (gateway name) id;
      };
    in
      map (line: let
        parts = rule line;
      in "host ${lib.elemAt parts 0} ${range} ${lib.elemAt parts 1}")
      entry.hba
      # Nothing else from outside, which a line for `all` addresses further
      # down would let in.
      ++ ["host all all ${range} reject"])
    cfg.gateways);

    idr.mesh.peers = lib.mapAttrs' (name: _:
      lib.nameValuePair (gateway name).id {
        inbound = {
          postgresql = {
            proto = "tcp";
            inherit (cfg) port;
          };
          patroni = {
            proto = "tcp";
            port = import ./api-port.nix;
          };
        };
      })
    cfg.gateways;

    idr.envoy.gateways =
      lib.mapAttrs (name: _: {
        ingress = {
          tlsListeners = lib.mkDefault ["postgresql"];
          envoy.resources = {
            listeners = [
              {
                name = "postgresql";
                filter_chains = map (certificate: {
                  name = certificate;
                  transport_socket = {
                    name = "envoy.transport_sockets.tls";
                    typed_config =
                      typed "transport_sockets.tls.v3.DownstreamTlsContext"
                      // {
                        common_tls_context = {
                          alpn_protocols = ["postgresql"];
                          tls_certificate_sds_secret_configs = [{name = certificate;}];
                        };
                      };
                  };
                  filters = [
                    {
                      name = "envoy.filters.network.tcp_proxy";
                      typed_config =
                        typed "filters.network.tcp_proxy.v3.TcpProxy"
                        // {
                          stat_prefix = cluster;
                          inherit cluster;
                          # A session may stay idle through a working day.
                          idle_timeout = "86400s";
                        };
                    }
                  ];
                }) (lib.attrNames (gateway name).ingress.certificates);
              }
            ];
            clusters = [primary];
          };
        };
      })
      cfg.gateways;
  };
}
