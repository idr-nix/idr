# Authelia's checks build on the mesh fixture: alpha runs etcd and the
# ingress, beta Authelia and what it protects, and is the browser too, as its
# connections reach alpha's published port from outside.
{
  top,
  withMesh ? true,
}: {
  lib,
  config,
  meshFixture,
  ...
}: let
  pkgs = config.nodes.alpha.nixpkgs.pkgs;
  fixtures = import ./fixtures.nix {inherit pkgs;};
  typed = type: {"@type" = "type.googleapis.com/envoy.extensions.${type}";};
  ingressId = "444444444444";
  autheliaId = "aaaaaaaaaaaa";
  hosts = {
    alpha = "2001:db8:1::1";
    beta = "2001:db8:1::2";
  };
  # A secret source of a fixture's file.
  file = name: {
    exec = "cat ${fixtures}/${name}";
    secrets = {};
  };
  psk = {exec = "printf %s ${meshFixture.psk}";};
  # Identity headers that only Authelia may set.
  identity = ["remote-user" "remote-groups" "remote-email" "remote-name"];

  # The ingress role, as in the README: the connection manager removes the
  # identity headers that clients send, then asks Authelia about the routes
  # that turn its filter on.
  manager = authorizeByDefault: {
    name = "envoy.filters.network.http_connection_manager";
    typed_config =
      typed "filters.network.http_connection_manager.v3.HttpConnectionManager"
      // {
        stat_prefix = "https";
        use_remote_address = true;
        normalize_path = true;
        merge_slashes = true;
        path_with_escaped_slashes_action = "UNESCAPE_AND_REDIRECT";
        common_http_protocol_options.headers_with_underscores_action = "REJECT_REQUEST";
        rds.route_config_name = "https";
        http_filters = [
          {
            name = "envoy.filters.http.header_mutation";
            typed_config =
              typed "filters.http.header_mutation.v3.HeaderMutation"
              // {mutations.request_mutations = map (header: {remove = header;}) identity;};
          }
          {
            name = "envoy.filters.http.ext_authz";
            disabled = !authorizeByDefault;
            typed_config =
              typed "filters.http.ext_authz.v3.ExtAuthz"
              // {
                transport_api_version = "V3";
                failure_mode_allow = false;
                status_on_error.code = "ServiceUnavailable";
                allowed_headers.patterns = map (header: {exact = header;}) ["authorization" "proxy-authorization" "accept" "cookie"];
                http_service = {
                  path_prefix = "/api/authz/ext-authz/";
                  server_uri = {
                    uri = "http://${autheliaId}.mesh:9091";
                    cluster = "${autheliaId}-authelia";
                    timeout = "3s";
                  };
                  # Another instance, when one has gone and the ingress does not
                  # know it yet.
                  retry_policy = {
                    retry_on = "connect-failure,reset";
                    num_retries = 2;
                  };
                  authorization_request.headers_to_add = [
                    {
                      key = "X-Forwarded-Proto";
                      value = "https";
                    }
                    {
                      key = "X-Forwarded-For";
                      value = "%DOWNSTREAM_DIRECT_REMOTE_ADDRESS_WITHOUT_PORT%";
                    }
                  ];
                  authorization_response = {
                    allowed_upstream_headers.patterns = map (header: {exact = header;}) identity;
                    allowed_client_headers.patterns = [{exact = "set-cookie";}];
                    allowed_client_headers_on_success.patterns = [{exact = "set-cookie";}];
                  };
                };
              };
          }
          {
            name = "envoy.filters.http.router";
            typed_config = typed "filters.http.router.v3.Router";
          }
        ];
      };
  };
  ingress = authorizeByDefault: port: modules: {config, ...}: {
    imports = [top.self.modules.service.envoy] ++ modules;
    idr.network.links.physical.publish.https = {
      proto = "tcp";
      sources = top.idr-lib.allNetworks;
      inherit port;
    };
    idr.mesh = {
      id = ingressId;
    };
    idr.envoy.httpRedirect.enable = false;
    idr.secrets.wildcard = file "wildcard.pem";
    idr.envoy.resources = {
      secrets = [
        {
          name = "wildcard";
          tls_certificate = {
            certificate_chain = config.idr.secrets.wildcard;
            private_key = config.idr.secrets.wildcard;
          };
        }
      ];
      listeners = [
        {
          name = "https";
          address.socket_address = {
            address = "::";
            port_value = port;
          };
          filter_chains = [
            {
              name = "wildcard";
              transport_socket = {
                name = "envoy.transport_sockets.tls";
                typed_config =
                  typed "transport_sockets.tls.v3.DownstreamTlsContext"
                  // {common_tls_context.tls_certificate_sds_secret_configs = [{name = "wildcard";}];};
              };
              filters = [(manager authorizeByDefault)];
            }
          ];
        }
      ];
      routes = [{name = "https";}];
    };
    systemd.service.wantedBy = lib.mkOverride 900 [];
  };

  # The protected application, which shows the request that it gets. Its
  # route turns on the ingress's authorization filter.
  whoami = {config, ...}: let
    name = "${config.idr.mesh.id}-whoami";
  in {
    imports = [top.self.modules.service.envoy-gateways];
    process.argv = [(lib.getExe pkgs.whoami) "-port" "8080"];
    systemd.service.serviceConfig.DynamicUser = true;
    # Only the ingress reaches it.
    idr.mesh.peers.${config.idr.envoy.gateways.public.id}.inbound.http = {
      proto = "tcp";
      port = 8080;
    };
    idr.envoy.gateways.public.ingress.envoy.resources = {
      routes = [
        {
          name = config.idr.envoy.gateways.public.ingress.routes;
          virtual_hosts = [
            {
              inherit name;
              domains = ["app.example.test"];
              typed_per_filter_config."envoy.filters.http.ext_authz" = typed "filters.http.ext_authz.v3.ExtAuthzPerRoute" // {check_settings = {};};
              routes = [
                {
                  match.prefix = "/";
                  route = {
                    cluster = name;
                    retry_policy = {
                      retry_on = "connect-failure";
                      num_retries = 2;
                    };
                  };
                }
              ];
            }
          ];
        }
      ];
      clusters = [
        {
          inherit name;
          type = "STRICT_DNS";
          dns_lookup_family = "V6_ONLY";
          connect_timeout = "1s";
          health_checks = [
            {
              timeout = "2s";
              interval = "5s";
              unhealthy_threshold = 2;
              healthy_threshold = 1;
              http_health_check.path = "/";
            }
          ];
          load_assignment = {
            cluster_name = name;
            endpoints = [
              {
                lb_endpoints = [
                  {
                    endpoint.address.socket_address = {
                      address = "${config.idr.mesh.id}.mesh";
                      port_value = 8080;
                    };
                  }
                ];
              }
            ];
          };
        }
      ];
    };
  };
in {
  imports = lib.optional withMesh (lib.modules.importApply ../../mesh/checks/fixture.nix {inherit top;});
  _module.args.autheliaFixture = {
    inherit fixtures file psk whoami ingressId autheliaId hosts;
    ingress = ingress false 443;
    ingressWithGlobalAuthz = ingress true 443;
    ingressWithGlobalAuthzOn = ingress true;
    wildcardSni = {
      idr.envoy.resources.listeners = [
        {
          name = "https";
          listener_filters = [
            {
              name = "envoy.filters.listener.tls_inspector";
              typed_config."@type" = "type.googleapis.com/envoy.extensions.filters.listener.tls_inspector.v3.TlsInspector";
            }
          ];
          filter_chain_matcher.matcher_tree = {
            input = {
              name = "server-name";
              typed_config."@type" = "type.googleapis.com/envoy.extensions.matching.common_inputs.network.v3.ServerNameInput";
            };
            custom_match = {
              name = "domains";
              typed_config = {
                "@type" = "type.googleapis.com/xds.type.matcher.v3.ServerNameMatcher";
                domain_matchers = [
                  {
                    domains = ["*.example.test"];
                    on_match.action = {
                      name = "wildcard";
                      typed_config = {
                        "@type" = "type.googleapis.com/google.protobuf.StringValue";
                        value = "wildcard";
                      };
                    };
                  }
                ];
              };
            };
          };
        }
      ];
    };
    # The README's configurations, with the fixtures' secrets.
    examples = import ./examples.nix {
      secret = name:
        file ({
            oidc-jwk = "oidc-jwk.pem";
            agentgateway-client-digest = "agentgateway-client-digest";
          }
          .${
            name
          }
          or name);
    };
    script = ''
      import json

      raw_headers = ""

      def https(host, path="/", jar=None, options="", data=None, machine=None, port=443):
          """A request from beta through the ingress, as (status, headers, body)."""
          machine = machine or beta
          cookies = f"--cookie /tmp/{jar} --cookie-jar /tmp/{jar} " if jar else ""
          body = f"--header 'Content-Type: application/json' --data '{json.dumps(data)}' " if data is not None else ""
          authority = host if port == 443 else f"{host}:{port}"
          status = machine.succeed(
              "rm -f /tmp/headers /tmp/body; curl --noproxy '*' --silent --show-error --max-time 15 "
              + f"--cacert ${fixtures}/ca.pem --resolve {host}:{port}:[${hosts.alpha}] "
              + f"--dump-header /tmp/headers --output /tmp/body --write-out '%{{http_code}}' {cookies}{body}{options} "
              + f"'https://{authority}{path}'"
          ).strip()
          global raw_headers
          raw_headers = machine.succeed("cat /tmp/headers").replace("\r", "")
          headers = raw_headers.lower()
          print(f"https://{host}{path} as {jar}: {status}")
          return int(status), headers, machine.succeed("cat /tmp/body")

      def portal_ready(timeout=90, protected=True, host="auth.example.test", port=443, path="/api/health"):
          """Until requests through the ingress reach Authelia."""
          hosts = "curl --silent --unix-socket /run/idr-envoy-ingress/admin http://admin/clusters | grep '^${autheliaId}-authelia::.*::health_flags::'"
          alpha.wait_until_succeeds(f"{hosts} | grep -q '::healthy$'", timeout=timeout)
          print(alpha.succeed(f"{hosts} || true"))
          beta.wait_until_succeeds(
              "curl --noproxy '*' --fail --silent --max-time 3 --cacert ${fixtures}/ca.pem "
              + f"--resolve {host}:{port}:[${hosts.alpha}] https://{host}:{port}{path}",
              timeout=timeout,
          )
          # And Envoy asks Authelia about requests, again and again: a
          # restarted instance leaves a gone address behind for a while.
          if protected:
              beta.wait_until_succeeds(
                  "for _ in 1 2 3 4 5 6; do test $(curl --noproxy '*' --silent --max-time 3 --cacert ${fixtures}/ca.pem "
                  + "--resolve app.example.test:443:[${hosts.alpha}] --header 'Accept: application/json' --output /dev/null "
                  + "--write-out '%{http_code}' https://app.example.test/) = 401 || exit 1; done",
                  timeout=timeout,
              )

      def login(jar, username, password, machine=None):
          (machine or beta).succeed(f"rm -f /tmp/{jar}")
          return https("auth.example.test", "/api/firstfactor", jar,
                       data={"username": username, "password": password, "keepMeLoggedIn": False},
                       machine=machine)

      def journal(machine, unit):
          return machine.succeed(f"journalctl --unit={unit} --output=cat --no-pager")
    '';
  };

  nodes =
    lib.mapAttrs (_: address: {
      networking.interfaces.eth1.ipv6.addresses = [
        {
          inherit address;
          prefixLength = 64;
        }
      ];
      networking.firewall.filterForward = true;
      environment.systemPackages = [pkgs.oath-toolkit];
    })
    hosts;
}
