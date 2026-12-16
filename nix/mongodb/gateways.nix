top: {
  config,
  lib,
  ...
}: let
  inherit (lib) types mkOption;
  cfg = config.idr.mongodb;
  id = config.idr.mesh.id;
  inherit (cfg.settings.net) port;
  name = "${id}-mongodb";
  cluster = {
    inherit name;
    type = "STRICT_DNS";
    dns_lookup_family = "V6_ONLY";
    connect_timeout = "5s";
    # A former primary's sessions end; while no member is the primary, none
    # starts.
    close_connections_on_host_health_failure = true;
    common_lb_config.healthy_panic_threshold.value = 0;
    health_checks = [
      {
        timeout = "2s";
        interval = "3s";
        no_traffic_interval = "3s";
        healthy_threshold = 1;
        unhealthy_threshold = 2;
        # OP_MSG hello on admin and the BSON boolean isWritablePrimary=true.
        tcp_health_check = {
          send.text = "340000000000000000000000dd07000000000000001f0000001068656c6c6f000100000002246462000600000061646d696e0000";
          receive = [{text = "0869735772697461626c655072696d6172790001";}];
        };
      }
    ];
    load_assignment = {
      cluster_name = name;
      endpoints = [
        {
          lb_endpoints = [
            {
              endpoint.address.socket_address = {
                address = "${id}.mesh";
                port_value = port;
              };
            }
          ];
        }
      ];
    };
  };
  gateway = n: config.idr.envoy.gateways.${n};
in {
  key = toString ./gateways.nix;
  imports = [top.self.modules.service.envoy-gateways];
  options.idr.mongodb.gateways = mkOption {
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
          description = "Import into the ingress service to receive this database listener.";
        };
      };
      config.module = (gateway name).module;
    }));
  };
  config = {
    idr.mesh.peers = lib.mkMerge (lib.mapAttrsToList (n: _: {
        ${(gateway n).id}.inbound = [
          {
            proto = "tcp";
            inherit port;
          }
        ];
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
