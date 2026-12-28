top: {
  config,
  lib,
  ...
}: let
  inherit (lib) types mkOption;
  cfg = config.idr.documentdb;
  id = config.idr.mesh.id;
  inherit (cfg) port;
  name = "${id}-documentdb";
  patroniPort =
    if cfg.backend == "postgresql"
    then config.idr.postgresql.patroni.apiPort
    else null;
  cluster = import ./upstream.nix {inherit id port name patroniPort;};
  gateway = n: config.idr.envoy.gateways.${n};
in {
  key = toString ./gateways.nix;
  imports = [top.self.modules.service.envoy-gateways];
  options.idr.documentdb.gateways = mkOption {
    default = {};
    description = "Team ingress by Envoy gateway name. Clients need a short-lived group certificate and a database login.";
    type = types.attrsOf (types.submodule ({name, ...}: {
      options = {
        ca = mkOption {
          type = types.path;
          description = "Public root certificate of the people's step-ca.";
        };
        groups = mkOption {
          type = types.nonEmptyListOf types.nonEmptyStr;
          description = "Groups admitted through this gateway by URI subject alternative name.";
        };
        module = mkOption {
          type = types.deferredModule;
          readOnly = true;
          description = "Import into the ingress service to receive this database listener and its mesh trust.";
        };
      };
      config.module = {
        imports = [(gateway name).module];
        idr.mesh.peers.${id}.trust = ["ca"];
      };
    }));
  };
  config = lib.mkIf config.idr.mesh.enable {
    idr.mesh.peers = lib.mkMerge (lib.mapAttrsToList (n: _: {
        ${(gateway n).id}.inbound = {
          documentdb = {
            proto = "tcp";
            inherit port;
          };
          patroni = lib.mkIf (patroniPort != null) {
            proto = "tcp";
            port = patroniPort;
          };
        };
      })
      cfg.gateways);
    idr.envoy.gateways =
      lib.mapAttrs (n: entry: {
        ingress = {
          tlsListeners = lib.mkDefault ["mongodb"];
          envoy.resources = {
            clusters = [cluster];
            listeners = [
              {
                name = "mongodb";
                filter_chains = map (cert: {
                  name = cert;
                  transport_socket = {
                    name = "envoy.transport_sockets.tls";
                    typed_config = {
                      "@type" = "type.googleapis.com/envoy.extensions.transport_sockets.tls.v3.DownstreamTlsContext";
                      require_client_certificate = true;
                      common_tls_context = {
                        tls_certificate_sds_secret_configs = [{name = cert;}];
                        validation_context = {
                          trusted_ca.filename = "${entry.ca}";
                          match_typed_subject_alt_names =
                            map (group: {
                              san_type = "URI";
                              matcher.exact = "urn:idr:group:${group}";
                            })
                            entry.groups;
                        };
                      };
                    };
                  };
                  filters = [
                    {
                      name = "envoy.filters.network.tcp_proxy";
                      typed_config = {
                        "@type" = "type.googleapis.com/envoy.extensions.filters.network.tcp_proxy.v3.TcpProxy";
                        stat_prefix = name;
                        cluster = name;
                        idle_timeout = "86400s";
                      };
                    }
                  ];
                }) (lib.attrNames (gateway n).ingress.certificates);
              }
            ];
          };
        };
      })
      cfg.gateways;
  };
}
