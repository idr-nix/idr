# Checks that need only evaluation: how idr.envoy becomes Envoy's files, and
# the SOPS recipients of a gateway in another project. And one that builds:
# validation while building refuses what Envoy refuses, with dummies for the
# files that Envoy reads on the machine.
top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    inherit (pkgs) pkgsLinux;
    args = {
      inherit top lib;
      inherit (pkgsLinux.stdenv.hostPlatform) system;
    };
    validation = import ../validation.nix {
      inherit lib;
      pkgs = pkgsLinux;
    };
    command = pkgsLinux.writeText "command" "${lib.getExe top.self.packages.${args.system}.envoy}\n";
    # A listener that serves TLS with a certificate and key from the machine.
    bootstrap = listener:
      pkgsLinux.writeText "validate.json" (builtins.toJSON {
        static_resources.listeners = [
          (lib.recursiveUpdate {
              name = "tls";
              address.socket_address = {
                address = "::1";
                port_value = 8443;
              };
              filter_chains = [
                {
                  transport_socket = {
                    name = "envoy.transport_sockets.tls";
                    typed_config = {
                      "@type" = "type.googleapis.com/envoy.extensions.transport_sockets.tls.v3.DownstreamTlsContext";
                      common_tls_context.tls_certificates = [
                        {
                          certificate_chain.filename = "/run/secrets/tls.pem";
                          private_key.filename = "/run/secrets/tls.pem";
                        }
                      ];
                    };
                  };
                  filters = [
                    {
                      name = "envoy.filters.network.direct_response";
                      typed_config."@type" = "type.googleapis.com/envoy.extensions.filters.network.direct_response.v3.Config";
                    }
                  ];
                }
              ];
            }
            listener)
        ];
      });
    validate = config: "${validation.validate} ${config} ${command} ${validation.dummies}";
    typo = {per_connection_buffer_limit_byte = 32768;};
  in {
    checks.envoy-evaluation = assert import ./configuration.nix args;
    assert import ./gateway-recipients.nix args;
    assert lib.assertMsg (import ./coraza-overrides.nix {
      inherit lib;
      inherit (top) idr-lib;
    }) "Envoy must reserve Coraza's per-filter configuration on each table its egress filter serves.";
      pkgs.runCommand "envoy-evaluation" {} "touch $out";

    checks.envoy-build-validation = pkgsLinux.runCommand "envoy-build-validation" {} ''
      ${validate (bootstrap {})} valid
      ! ${validate (bootstrap typo)} refused 2> refused.log
      grep --quiet "Envoy refuses this configuration" refused.log
      # Envoy's error shows the whole configuration, dummies included.
      ! ${validate (bootstrap {address.socket_address.port_value = 70000;})} constrained 2> constrained.log
      grep --quiet "Proto constraint validation failed" constrained.log
      # And as JSON, dummies included, for a value of the wrong type.
      ! ${validate (bootstrap {address.socket_address.port_value = "https";})} mistyped 2> mistyped.log
      grep --quiet "Unable to parse JSON as proto" mistyped.log
      # A file of another kind leaves the typo to the deployment.
      ${validate (bootstrap (typo
        // {
          filter_chains = [
            {
              filters = [
                {
                  name = "envoy.filters.network.direct_response";
                  typed_config = {
                    "@type" = "type.googleapis.com/envoy.extensions.filters.network.direct_response.v3.Config";
                    response.filename = "/etc/motd";
                  };
                }
              ];
            }
          ];
        }))} skipped 2> skipped.log
      grep --quiet "Not validated while building.*reads /etc/motd" skipped.log
      ${validate (bootstrap {
        filter_chains = [
          {
            filters = [
              {
                name = "envoy.filters.network.direct_response";
                typed_config = {
                  "@type" = "type.googleapis.com/envoy.extensions.filters.network.direct_response.v3.Config";
                  response.environment_variable = "IDR_TEST_RESPONSE";
                };
              }
            ];
          }
        ];
      })} environment 2> environment.log
      grep --quiet "Not validated while building.*environment variable IDR_TEST_RESPONSE" environment.log
      # A route's path, or a cookie's, is a request's, not a file on the
      # machine.
      ! ${validate (bootstrap {
        filter_chains = [
          {
            filters = [
              {
                name = "envoy.filters.network.http_connection_manager";
                typed_config = {
                  "@type" = "type.googleapis.com/envoy.extensions.filters.network.http_connection_manager.v3.HttpConnectionManager";
                  stat_prefix = "test";
                  route_config.virtual_hosts = [
                    {
                      name = "test";
                      domains = ["*"];
                      routes = [
                        {
                          match.safe_regex.regex = "/api/v1/(users";
                          route = {
                            cluster = "test";
                            hash_policy = [
                              {
                                cookie = {
                                  name = "test";
                                  path = "/";
                                };
                              }
                            ];
                          };
                        }
                      ];
                    }
                  ];
                  http_filters = [
                    {
                      name = "envoy.filters.http.router";
                      typed_config."@type" = "type.googleapis.com/envoy.extensions.filters.http.router.v3.Router";
                    }
                  ];
                };
              }
            ];
          }
        ];
      })} regex 2> regex.log
      grep --quiet "Envoy refuses this configuration" regex.log
      # Metadata is data, also where it names an environment variable.
      ! ${validate (bootstrap (typo // {metadata.filter_metadata.test.environment_variable = "IDR_TEST";}))} metadata 2> metadata.log
      grep --quiet "Envoy refuses this configuration" metadata.log
      # A broken file in the store fails the build, whatever its path.
      ! ${validate (bootstrap {
        filter_chains = [
          {
            transport_socket = {
              name = "envoy.transport_sockets.tls";
              typed_config = {
                "@type" = "type.googleapis.com/envoy.extensions.transport_sockets.tls.v3.DownstreamTlsContext";
                common_tls_context = {
                  tls_certificates = [
                    {
                      certificate_chain.filename = "/run/secrets/tls.pem";
                      private_key.filename = "/run/secrets/tls.pem";
                    }
                  ];
                  validation_context = {
                    trusted_ca.filename = "${pkgsLinux.writeTextDir "etc/ssl/certs/ca-bundle.crt" "garbage"}/etc/ssl/certs/ca-bundle.crt";
                    # Within the store path's text, not the store path.
                    watched_directory.path = "/etc";
                  };
                };
              };
            };
            filters = [
              {
                name = "envoy.filters.network.direct_response";
                typed_config."@type" = "type.googleapis.com/envoy.extensions.filters.network.direct_response.v3.Config";
              }
            ];
          }
        ];
      })} stored 2> stored.log
      grep --quiet "Envoy refuses this configuration" stored.log
      # So does a file that Envoy watches on the machine.
      ${validate (pkgsLinux.writeText "validate.json" (builtins.toJSON {
        layered_runtime.layers = [
          {
            name = "disk";
            # Envoy also takes lowerCamelCase.
            disk_layer.symlinkRoot = "/persist/envoy/runtime";
          }
        ];
      }))} watched 2> watched.log
      grep --quiet "The deployment validates the rest" watched.log
      touch $out
    '';
  };
}
