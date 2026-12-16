top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    guestPkgs = pkgs.pkgsLinux;
    attachment = import ../../testing/mesh-attachment.nix {inherit top lib pkgs;};
    domain = "vault.example.test";
    statusDomain = "status.example.test";
    externalDomain = "external.example.test";
    # Certificates as idr-update-certs saves them, told apart by subject:
    # first and rotated for Vaultwarden, status for the ingress itself.
    fixtures = ./fixtures;
    typed = type: {"@type" = "type.googleapis.com/envoy.extensions.${type}";};
    hosts = {
      alpha.address = "2001:db8:1::1";
      beta.address = "2001:db8:1::2";
    };
    ingressId = "444444444444";
    vaultwardenId = "555555555555";

    # A reusable Vaultwarden service module, as in the README: it knows no
    # environment, and generates the module that an ingress imports.
    vaultwarden = {
      config,
      lib,
      systemdPackage,
      ...
    }: let
      cfg = config.vaultwarden;
      environment = config.idr.secrets.vaultwarden-env;
      name = "${config.idr.mesh.id}-vaultwarden";
    in {
      imports = [top.self.modules.service.envoy-gateways];

      options.vaultwarden = {
        package = lib.mkOption {
          type = lib.types.package;
          default = top.inputs.nixpkgs.legacyPackages.${systemdPackage.stdenv.hostPlatform.system}.vaultwarden;
          description = "Vaultwarden package to run.";
        };
        domains = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          description = "Domains that Vaultwarden is served at; the first is its own address.";
        };
        port = lib.mkOption {
          type = lib.types.port;
          default = 8000;
          description = "Port Vaultwarden listens on in its mesh namespace.";
        };
        adminToken = lib.mkOption {
          type = top.idr-lib.types.secret;
          description = "Token for the admin page.";
        };
      };

      config = {
        idr.secrets.vaultwarden-env.secrets.ADMIN_TOKEN = cfg.adminToken;

        process.argv = [(lib.getExe cfg.package)];
        systemd.service = {
          wants = [environment.restartTarget];
          after = [environment.restartTarget];
          partOf = [environment.restartTarget];
          environment = {
            DOMAIN = "https://${lib.head cfg.domains}";
            ROCKET_ADDRESS = "::";
            ROCKET_PORT = toString cfg.port;
            DATA_FOLDER = "/var/lib/vaultwarden";
            WEB_VAULT_FOLDER = "${cfg.package.webvault}/share/vaultwarden/vault";
          };
          serviceConfig = {
            DynamicUser = true;
            StateDirectory = "vaultwarden";
            EnvironmentFile = environment.path;
          };
        };

        # The ingress connects to the service's port.
        idr.mesh.peers.${config.idr.envoy.gateways.public.id}.inbound.http = {
          proto = "tcp";
          inherit (cfg) port;
        };

        # For the ingress: a virtual host in its route table, and a cluster.
        idr.envoy.gateways.public.ingress.envoy.meshClusters.${name} = {
          peer = config.idr.mesh.id;
          inherit (cfg) port;
        };
        idr.envoy.gateways.public.ingress.envoy.resources = {
          routes = [
            {
              name = config.idr.envoy.gateways.public.ingress.routes;
              virtual_hosts = [
                {
                  inherit name;
                  inherit (cfg) domains;
                  routes = [
                    {
                      match.prefix = "/";
                      # No timeout for long downloads and the notifications WebSocket.
                      route = {
                        cluster = name;
                        timeout = "0s";
                      };
                    }
                  ];
                  request_headers_to_add = [
                    {
                      header = {
                        key = "x-real-ip";
                        value = "%DOWNSTREAM_REMOTE_ADDRESS_WITHOUT_PORT%";
                      };
                      append_action = "OVERWRITE_IF_EXISTS_OR_ADD";
                    }
                  ];
                }
              ];
            }
          ];
        };
      };
    };
  in {
    checks.envoy-ingress = pkgs.testers.runNixOSTest ({meshFixture, ...}: let
      # An ordinary service and Pods.
      vault = {
        imports = [vaultwarden];
        idr.mesh.id = vaultwardenId;
        vaultwarden = {
          domains = [domain];
          adminToken = meshFixture.secret "admin-token";
        };
        idr.envoy.gateways.public = {
          id = ingressId;
          psk.exec = "printf %s ${meshFixture.psk}";
          ingress.coraza = {
            mode = "block";
            crs = false;
            afterCRS = [''SecRule REQUEST_HEADERS:X-Policy-Test "@streq marked" "id:10001,phase:1,deny,status:403,log"''];
          };
          ingress.certificates = [
            {
              name = "tls-vault";
              sopsFile = fixtures + "/vault-first.enc.json";
              recipientMachines = [];
            }
          ];
        };
      };
      pods = attachment.declare meshFixture.prefix {vaultwarden.declaration = vault;};
    in {
      imports = [(lib.modules.importApply ../../mesh/checks/fixture.nix {inherit top;})];
      name = "envoy-ingress";

      nodes = lib.mkMerge [
        (lib.mapAttrs (name: host: {
            networking.interfaces.eth1.ipv6.addresses = [
              {
                inherit (host) address;
                prefixLength = 64;
              }
            ];
            networking.firewall.filterForward = true;
          })
          hosts)
        {
          # The ingress role: its listeners for HTTPS and HTTP/3, each with a
          # filter chain per certificate, the route table, and the module that
          # Vaultwarden's service generated.
          alpha = {
            # A collector, for which the ingress writes Envoy's statistics.
            imports = [
              (lib.modules.importApply ../../telemetry/checks/collector.nix {
                inherit top;
                meshId = "7e1e00000001";
              })
            ];
            # The ingress's session ticket keys.
            systemd.tmpfiles.rules = [
              "C /run/mesh-test-secrets/ticket-keys 0440 root root - ${guestPkgs.runCommand "ticket-keys" {} "head -c 80 /dev/urandom > $out"}"
            ];
            # The DNS server of the machine's network.
            services.dnsmasq = {
              enable = true;
              resolveLocalQueries = false;
              settings = {
                listen-address = "::1";
                bind-interfaces = true;
                no-resolv = true;
                no-hosts = true;
                address = "/${externalDomain}/${hosts.beta.address}";
              };
            };
            idr.network.dns.nameservers = ["::1"];
            system.services.ingress = {
              config,
              lib,
              ...
            }: let
              certificates = lib.filter (secret: secret ? tls_certificate) config.idr.envoy.resources.secrets;
              tls = secret: {common_tls_context.tls_certificate_sds_secret_configs = [{inherit (secret) name;}];};
              # The requested domain (SNI) picks the filter chain of its
              # certificate. Applications add their domains to domain_matchers.
              byDomain.matcher_tree = {
                input = {
                  name = "server-name";
                  typed_config = typed "matching.common_inputs.network.v3.ServerNameInput";
                };
                custom_match = {
                  name = "domains";
                  typed_config."@type" = "type.googleapis.com/xds.type.matcher.v3.ServerNameMatcher";
                };
              };
              manager = options: {
                name = "envoy.filters.network.http_connection_manager";
                typed_config =
                  typed "filters.network.http_connection_manager.v3.HttpConnectionManager"
                  // {
                    # Requests are internal by the client's address, not by an
                    # X-Forwarded-For that it sends.
                    use_remote_address = true;
                    rds.route_config_name = "https";
                    http_filters = [
                      {
                        name = "envoy.filters.http.router";
                        typed_config = typed "filters.http.router.v3.Router";
                      }
                    ];
                  }
                  // options;
              };
            in {
              imports = [
                top.self.modules.service.envoy
                pods.services.vaultwarden.idr.envoy.gateways.public.module
              ];
              idr.network.links.physical.publish = {
                https = {
                  proto = "tcp";
                  sources = top.idr-lib.allNetworks;
                  port = 443;
                };
                http3 = {
                  proto = "udp";
                  sources = top.idr-lib.allNetworks;
                  port = 443;
                };
              };
              idr.mesh = {
                id = ingressId;
                tls = {
                  caSecret = meshFixture.secret "psk";
                  certificates.first.names = ["ingress.example.test"];
                };
              };
              idr.envoy.resources = {
                listeners = [
                  {
                    name = "https";
                    address.socket_address = {
                      address = "::";
                      port_value = 443;
                      ipv4_compat = true;
                    };
                    listener_filters = [
                      {
                        name = "envoy.filters.listener.tls_inspector";
                        typed_config = typed "filters.listener.tls_inspector.v3.TlsInspector";
                      }
                    ];
                    filter_chain_matcher = byDomain;
                    filter_chains =
                      map (secret: {
                        inherit (secret) name;
                        transport_socket = {
                          name = "envoy.transport_sockets.tls";
                          typed_config = typed "transport_sockets.tls.v3.DownstreamTlsContext" // tls secret // {session_ticket_keys_sds_secret_config.name = "ticket-keys";};
                        };
                        filters = [
                          (manager {
                            stat_prefix = "https";
                            upgrade_configs = [{upgrade_type = "websocket";}];
                          })
                        ];
                      })
                      certificates;
                  }
                  {
                    name = "http3";
                    address.socket_address = {
                      protocol = "UDP";
                      address = "::";
                      port_value = 443;
                      ipv4_compat = true;
                    };
                    udp_listener_config.quic_options = {};
                    filter_chain_matcher = byDomain;
                    filter_chains =
                      map (secret: {
                        inherit (secret) name;
                        transport_socket = {
                          name = "envoy.transport_sockets.quic";
                          typed_config =
                            typed "transport_sockets.quic.v3.QuicDownstreamTransport"
                            // {downstream_tls_context = tls secret;};
                        };
                        filters = [
                          (manager {
                            stat_prefix = "http3";
                            codec_type = "HTTP3";
                            http3_protocol_options = {};
                          })
                        ];
                      })
                      certificates;
                  }
                ];
                # Envoy reads the session ticket keys only when this resource
                # changes.
                secrets = [
                  {
                    name = "ticket-keys";
                    session_ticket_keys.keys = [(meshFixture.secret "ticket-keys")];
                  }
                ];
                # Applications add virtual hosts. Alt-Svc tells clients that
                # HTTP/3 is available.
                routes = [
                  {
                    name = "https";
                    response_headers_to_add = [
                      {
                        header = {
                          key = "alt-svc";
                          value = "h3=\":443\"; ma=86400";
                        };
                      }
                    ];
                  }
                ];
              };
              systemd.service.wantedBy = lib.mkOverride 900 [];
            };
            system.services.local-proxy = {
              imports = [top.self.modules.service.envoy];
              idr.network.join = "ingress";
              idr.envoy.httpRedirect = {
                enable = true;
                port = 8081;
              };
              systemd.service.wantedBy = lib.mkOverride 900 [];
            };
            # A deployment starts reloads in the order of the names: this one
            # before the resolver's.
            system.services.client = {
              idr.network.join = "ingress";
              process.argv = [(lib.getExe' guestPkgs.coreutils "sleep") "infinity"];
              systemd.service = {
                wantedBy = lib.mkOverride 900 [];
                serviceConfig.ExecReload = lib.mkDefault (lib.getExe' guestPkgs.coreutils "true");
              };
            };
            # Deployments: one adds a domain with its route and the ingress's
            # own certificate, and an outside server with what reaching it
            # takes, one renews Vaultwarden's certificate, one changes a
            # bootstrap argument, one routes to a missing cluster and renews
            # the certificate too.
            specialisation = let
              # The role's file once idr-update-certs renews the certificate.
              renewal.system.services.ingress.idr.secrets.tls-vault.sopsFile =
                lib.mkForce (fixtures + "/vault-rotated.enc.json");
              arguments.system.services.ingress.idr.envoy.args = ["--drain-time-s" "60"];
              unbindable = {
                name = "unbindable";
                address.socket_address = {
                  address = "2001:db8:ffff::1";
                  port_value = 8443;
                };
                filter_chains = [
                  {
                    filters = [
                      {
                        name = "envoy.filters.network.direct_response";
                        typed_config."@type" = "type.googleapis.com/envoy.extensions.filters.network.direct_response.v3.Config";
                      }
                    ];
                  }
                ];
              };
              status = action: {
                system.services.ingress.idr.envoy.resources.routes = [
                  {
                    name = "https";
                    virtual_hosts = [
                      {
                        name = "status";
                        domains = [statusDomain];
                        routes = [({match.prefix = "/";} // action)];
                      }
                    ];
                  }
                ];
              };
            in {
              updated.configuration = {
                imports = [
                  (status {
                    direct_response = {
                      status = 200;
                      body.inline_string = "updated";
                    };
                  })
                ];
                system.services.client.systemd.service = {
                  reloadTriggers = [externalDomain];
                  serviceConfig.ExecReload = "${lib.getExe guestPkgs.getent} ahostsv6 ${externalDomain}";
                };
                system.services.ingress = {config, ...}: let
                  sopsFile = fixtures + "/status.enc.json";
                  client = config.idr.mesh.tls.certificates.second;
                in {
                  idr.network.links.physical.publish.http = {
                    proto = "tcp";
                    port = config.idr.envoy.httpRedirect.port;
                    sources = [hosts.beta.address];
                  };
                  # The reload needs both, new with it, for the external cluster.
                  idr.network.dns.upstream = "physical";
                  idr.mesh.tls.certificates.second.names = ["ingress.example.test"];
                  idr.envoy.resources.clusters = [
                    {
                      name = "external";
                      type = "STRICT_DNS";
                      dns_lookup_family = "V6_ONLY";
                      load_assignment = {
                        cluster_name = "external";
                        endpoints = [
                          {
                            lb_endpoints = [
                              {
                                endpoint.address.socket_address = {
                                  address = externalDomain;
                                  port_value = 443;
                                };
                              }
                            ];
                          }
                        ];
                      };
                      transport_socket = {
                        name = "envoy.transport_sockets.tls";
                        typed_config =
                          typed "transport_sockets.tls.v3.UpstreamTlsContext"
                          // {
                            common_tls_context.tls_certificates = [
                              {
                                certificate_chain.filename = client.cert;
                                private_key.filename = client.key;
                              }
                            ];
                          };
                      };
                    }
                  ];
                  idr.secrets.tls-status = {
                    inherit sopsFile;
                    key = "tls-status_cert_pem";
                  };
                  idr.envoy.resources = {
                    secrets = [
                      {
                        name = "tls-status";
                        tls_certificate = {
                          certificate_chain = config.idr.secrets.tls-status;
                          private_key = config.idr.secrets.tls-status;
                        };
                      }
                    ];
                    listeners = map (name: {
                      inherit name;
                      filter_chain_matcher.matcher_tree.custom_match.typed_config.domain_matchers = [
                        {
                          domains = top.idr-lib.certificateDomains "tls-status" sopsFile;
                          on_match.action = {
                            name = "tls-status";
                            typed_config = {
                              "@type" = "type.googleapis.com/google.protobuf.StringValue";
                              value = "tls-status";
                            };
                          };
                        }
                      ];
                    }) ["https" "http3"];
                  };
                };
              };
              renewed.configuration = renewal;
              broken.configuration.imports = [
                (status {route.cluster = "missing";})
                renewal
                # Envoy reads this file on the machine, so the deployment
                # validates the configuration, not its build.
                {
                  system.services.ingress.idr.envoy.resources.routes = [
                    {
                      name = "https";
                      virtual_hosts = [
                        {
                          name = "hostname";
                          domains = ["hostname.test"];
                          routes = [
                            {
                              match.prefix = "/";
                              direct_response = {
                                status = 200;
                                body.filename = "/etc/hostname";
                              };
                            }
                          ];
                        }
                      ];
                    }
                  ];
                }
              ];
              arguments.configuration = arguments;
              sandboxed.configuration = {
                imports = [arguments];
                system.services.ingress.systemd.service.serviceConfig.InaccessiblePaths = ["/etc/hostname"];
              };
              # Valid, but the namespace has no such address.
              unbindable.configuration = {
                imports = [arguments];
                system.services.ingress.idr.envoy.resources.listeners = [unbindable];
              };
              # Valid, but its new Envoy cannot open the admin interface on an
              # address that the namespace lacks.
              failing.configuration = {
                imports = [arguments];
                system.services.ingress.idr.envoy.admin.address.socket_address = {
                  address = "2001:db8:ffff::1";
                  port_value = 9901;
                };
              };
            };
          };
          # The Vaultwarden role: the environment and its secrets.
          beta = {
            idr.mesh.templates = pods.policies;
            environment.systemPackages = [guestPkgs.openssl];
            systemd.tmpfiles.rules = [
              "C /run/mesh-test-secrets/admin-token 0400 root root - ${guestPkgs.writeText "admin-token" "public-test-admin-token"}"
            ];
            system.services.vaultwarden = {
              imports = [vault];
              idr.mesh.healthChecks.admission = {
                exec = ["${lib.getExe' guestPkgs.coreutils "test"}" "!" "-e" "/run/pause-vaultwarden"];
                intervalSeconds = 1;
                successThreshold = 1;
                failureThreshold = 1;
              };
              systemd.service.wantedBy = lib.mkOverride 900 [];
            };
          };
        }
      ];

      testScript =
        meshFixture.script
        + attachment.script
        + ''
          setup_mesh()
          beta.succeed("systemctl start vaultwarden.service")
          alpha.succeed("systemctl start ingress.service")
          alpha.wait_for_unit("ingress.service")
          alpha.succeed("systemctl start client.service")
          wait_registered(beta, "vaultwarden")
          wait_registered(alpha, "ingress")

          def get(address, path="/alive", host="${domain}", options="", http3=False):
              target = f"[{address}]" if ":" in address else address
              curl = "${lib.getExe guestPkgs.curl} --http3-only" if http3 else "curl"
              return (
                  f"{curl} --noproxy '*' --fail --silent --show-error --max-time 4 --cacert /tmp/ca.pem "
                  + f"--resolve {host}:443:{target} {options} https://{host}{path}"
              )

          def invocation():
              return alpha.succeed("systemctl show ingress.service --property=InvocationID,MainPID").strip()

          # Serving Envoys: a reload's validation runs without an epoch.
          def envoys():
              return set(alpha.succeed("for p in $(pgrep -x envoy); do grep -qa -- --restart-epoch /proc/$p/cmdline 2>/dev/null && echo $p; done; true").split())

          # The subject of the certificate that the ingress presents, if any.
          def subject(options="-servername ${domain}"):
              return beta.succeed(
                  f"openssl s_client -connect '[2001:db8:1::1]:443' {options} < /dev/null 2> /dev/null"
                  + " | openssl x509 -noout -subject 2> /dev/null || echo none"
              ).strip()

          # The same over HTTP/3, as curl reports it.
          def subject_http3():
              return beta.succeed(
                  get("2001:db8:1::1", options="--verbose", http3=True)
                  + " 2>&1 | grep --only-matching 'subject: CN=[a-z]*' | head -1 || true"
              ).strip()

          # Requests from beta every 100 ms while alpha changes; none may fail.
          def start_probe(name, http3=False):
              beta.succeed(
                  f"rm -f /tmp/{name}; (for _ in $(seq 150); do "
                  + get("2001:db8:1::1", http3=http3)
                  + f" > /dev/null 2>&1 || echo failed; sleep 0.1; done > /tmp/{name}; echo finished >> /tmp/{name})"
                  + " > /dev/null 2>&1 &"
              )

          def finish_probe(name):
              beta.wait_until_succeeds(f"grep -q finished /tmp/{name}", timeout=120)
              assert beta.succeed(f"cat /tmp/{name}").strip() == "finished", name

          # Failed admin logins that Vaultwarden logged from an address.
          def admin_failures(source):
              return int(beta.succeed(
                  f"(journalctl --unit=vaultwarden.service --output=cat --grep='Invalid admin token. IP: {source}$' || true) | wc -l"
              ))

          # One HTTPS connection that beta keeps open, sending a request on demand.
          def request_on_connection():
              beta.succeed(
                  "printf 'GET /alive HTTP/1.1\\r\\nHost: ${domain}\\r\\n\\r\\n' > /tmp/connection.in"
              )

          # Bodies end without a newline, so status lines can start mid-line.
          def responses_on_connection(count):
              beta.wait_until_succeeds(
                  f"test $(grep -o 'HTTP/1.1 200' /tmp/connection.out | wc -l) = {count}", timeout=30
              )

          beta.succeed("cp ${fixtures}/ca.pem /tmp/ca.pem")

          with subtest("resources go to watched files, and validation inlines them"):
              xds = "/etc/system-services/ingress/xds"
              listeners = {listener["name"]: listener for listener in json.loads(alpha.succeed(f"cat {xds}/listeners/lds.json"))["resources"]}
              # The ingress also has the redirect from plain HTTP.
              assert sorted(listeners) == ["http", "http3", "https"], listeners
              for listener in [listeners["https"], listeners["http3"]]:
                  assert [chain["name"] for chain in listener["filter_chains"]] == ["tls-vault"], listener
                  matchers = listener["filter_chain_matcher"]["matcher_tree"]["custom_match"]["typed_config"]["domain_matchers"]
                  assert [(m["domains"], m["on_match"]["action"]["name"]) for m in matchers] == [(["${domain}"], "tls-vault")], matchers
              manager = listeners["https"]["filter_chains"][0]["filters"][0]["typed_config"]
              assert manager["rds"]["config_source"]["path_config_source"]["path"].startswith("/run/idr-envoy-ingress/xds/routes/")
              tables = [json.loads(alpha.succeed(f"cat {path}"))["resources"][0] for path in alpha.succeed(f"ls {xds}/routes/*/route.json").split()]
              routes = next(table for table in tables if table["name"] == "https")
              assert [host["name"] for host in routes["virtual_hosts"]] == ["${vaultwardenId}-vaultwarden"], routes
              inlined = json.loads(alpha.succeed("cat /etc/system-services/ingress/validate.json"))
              https = next(listener for listener in inlined["static_resources"]["listeners"] if listener["name"] == "https")
              hosts = https["filter_chains"][0]["filters"][0]["typed_config"]["route_config"]["virtual_hosts"]
              assert [host["name"] for host in hosts] == ["${vaultwardenId}-vaultwarden"], hosts
              assert "PRIVATE KEY" not in alpha.succeed(f"cat {xds}/secrets/*/secret.json /etc/system-services/ingress/*.json")
              assert set(alpha.succeed("stat --format=%a /run/idr-envoy-ingress/secrets/*").split()) == {"400"}
              # The certificate and its key are one file.
              certificate = json.loads(alpha.succeed(f"cat $(grep -l tls_certificate {xds}/secrets/*/secret.json)"))
              tls = certificate["resources"][0]["tls_certificate"]
              assert tls["certificate_chain"] == tls["private_key"], tls

          def http(address):
              return f"curl --noproxy '*' --silent --show-error --max-time 4 --dump-header - --output /dev/null --resolve ${domain}:80:{address} http://${domain}/alive"

          redirect = http("[${hosts.alpha.address}]")
          with subtest("the HTTP redirect works inside the ingress but is private by default"):
              headers = alpha.succeed(inside(http("127.0.0.1"), "ingress"))
              assert headers.startswith("HTTP/1.1 301"), headers
              assert "location: https://${domain}/alive" in headers.lower(), headers
              beta.fail(redirect)

          with subtest("Envoy's statistics reach the telemetry collector"):
              for path in ["/run/idr-envoy-ingress/envoy.prom", "/run/idr-telemetry/files/ingress/envoy.prom"]:
                  alpha.wait_until_succeeds(f"grep -qx 'envoy_server_live{{service=\"ingress\"}} 1' {path}", timeout=60)
              owner = int(alpha.succeed("stat -c %u /run/idr-envoy-ingress/envoy.prom"))
              assert owner != 0 and owner == int(alpha.succeed("stat -c %u /run/idr-envoy-ingress"))

          with subtest("a second Envoy shares the ingress's network and writes its own metrics"):
              alpha.succeed("systemctl start local-proxy.service")
              headers = alpha.succeed(inside("curl -sS -I http://127.0.0.1:8081/", "ingress"))
              assert headers.startswith("HTTP/1.1 301"), headers
              path = "/run/idr-envoy-local-proxy/envoy.prom"
              alpha.wait_until_succeeds(f"grep -qx 'envoy_server_live{{service=\"local-proxy\"}} 1' {path}", timeout=60)
              alpha.succeed("systemctl stop local-proxy.service", f"test ! -e {path}")

          with subtest("published HTTPS and HTTP/3 reach Vaultwarden over the mesh with the client's address"):
              for address in ["2001:db8:1::1", "192.168.1.1"]:
                  beta.wait_until_succeeds(get(address), timeout=90)
                  beta.wait_until_succeeds(get(address, http3=True), timeout=30)
              beta.succeed(get("2001:db8:1::1", path="/admin"))
              assert 'alt-svc: h3=":443"' in beta.succeed(get("2001:db8:1::1", options="--include")).lower()
              # Vaultwarden logs a failed admin login with the client's address,
              # also when the client claims another one.
              for address, source in [("2001:db8:1::1", "2001:db8:1::2"), ("192.168.1.1", "192.168.1.2")]:
                  for http3 in [False, True]:
                      before = admin_failures(source)
                      beta.fail(get(address, path="/admin", options="--data token=wrong --header 'X-Real-IP: 203.0.113.9'", http3=http3))
                      retry(lambda _: admin_failures(source) > before, timeout_seconds=30)
              beta.fail(get("2001:db8:1::1", host="${statusDomain}", path="/"))

          with subtest("the application's policy protects both HTTPS and HTTP/3"):
              options = "--no-fail --output /dev/null --write-out '%{http_code}' -H 'X-Policy-Test: marked'"
              for http3 in [False, True]:
                  assert beta.succeed(get("2001:db8:1::1", options=options, http3=http3)).strip() == "403"

          with subtest("mesh readiness withdraws and restores an upstream without an Envoy reload"):
              original = envoys()
              eds = "/run/idr-envoy-ingress/xds/endpoints/idr-mesh-${vaultwardenId}-8000/endpoints.json"
              state = f"jq -er '.resources[0].endpoints[0].lb_endpoints[0].health_status' {eds}"
              status = get("2001:db8:1::1", options="--no-fail --output /dev/null --write-out '%{http_code}'")
              alpha.succeed(f"test $({state}) = HEALTHY")
              beta.succeed("touch /run/pause-vaultwarden")
              alpha.wait_until_succeeds(f"test $({state}) = UNHEALTHY", timeout=60)
              beta.wait_until_succeeds(f'test "$({status})" = 503', timeout=30)
              beta.succeed("rm /run/pause-vaultwarden")
              alpha.wait_until_succeeds(f"test $({state}) = HEALTHY", timeout=60)
              beta.wait_until_succeeds(get("2001:db8:1::1"), timeout=30)
              assert envoys() == original

          with subtest("an attached replica takes requests while it is ready and the ordinary one is not"):
              replica = Attachment(beta, "vaultwarden", "replica")
              replica.start("${lib.getExe guestPkgs.busybox} httpd -f -p '[::]:8000' -h ${guestPkgs.writeTextDir "alive" "attached"}")
              replica.wait_connected(alpha, "ingress")
              beta.succeed("touch /run/pause-vaultwarden")
              # It reported nothing yet.
              alpha.wait_until_succeeds(f"test $(jq '[.resources[0].endpoints[].lb_endpoints[]] | length' {eds}) = 2", timeout=30)
              beta.wait_until_succeeds(f'test "$({status})" = 503', timeout=60)
              replica.readiness("ready")
              assert beta.wait_until_succeeds(get("2001:db8:1::1"), timeout=60) == "attached"
              beta.succeed(get("2001:db8:1::1", options="--header 'X-Policy-Test: marked'") + " && false || test $? = 22")
              replica.readiness("draining")
              beta.wait_until_succeeds(f'test "$({status})" = 503', timeout=60)
              replica.detach()
              replica.wait_gone(alpha, "ingress")
              alpha.wait_until_succeeds(f"test $(jq '[.resources[0].endpoints[].lb_endpoints[]] | length' {eds}) = 1", timeout=30)
              beta.succeed("rm /run/pause-vaultwarden")
              beta.wait_until_succeeds(get("2001:db8:1::1"), timeout=60)
              assert envoys() == original

          with subtest("a WebSocket stays open past Envoy's default route timeout"):
              # Vaultwarden's anonymous notification hub accepts any token.
              beta.succeed(
                  "(rc=0; curl --noproxy '*' --silent --http1.1 --include --no-buffer --max-time 17 --cacert /tmp/ca.pem"
                  + " --resolve ${domain}:443:[2001:db8:1::1]"
                  + " --header 'Connection: Upgrade' --header 'Upgrade: websocket'"
                  + " --header 'Sec-WebSocket-Version: 13' --header 'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ=='"
                  + " 'https://${domain}/notifications/anonymous-hub?Token=test' > /tmp/websocket || rc=$?;"
                  + " echo $rc > /tmp/websocket-exit) </dev/null >/dev/null 2>&1 &"
              )
              beta.wait_until_succeeds("grep -F 'HTTP/1.1 101' /tmp/websocket", timeout=10)
              # The handshake has passed Coraza, and the upgraded connection
              # stays open without holding an external-processing stream.
              alpha.wait_until_succeeds("curl -fsS --unix-socket /run/idr-envoy-ingress/admin "
                                        + "'http://localhost/stats?filter=upstream_rq_active' "
                                        + "| grep -Fx 'cluster.idr-coraza.upstream_rq_active: 0'", timeout=8)
              beta.fail("test -e /tmp/websocket-exit")
              # Still open when curl gave up after 17 seconds.
              beta.wait_until_succeeds("grep -Fx 28 /tmp/websocket-exit", timeout=30)

          with subtest("only a certificate's domains get a certificate"):
              assert subject() == "subject=CN=first", subject()
              for options in ["-servername other.example.test", "-servername ${statusDomain}", "-noservername"]:
                  assert subject(options) == "none", options
              beta.fail(get("2001:db8:1::1", host="other.example.test", http3=True))

          before = invocation()
          processes = envoys()
          lookup = inside("getent ahostsv6 ${externalDomain}", "ingress")
          alpha.fail(lookup)
          def resolver_reloads():
              return int(alpha.succeed("(journalctl --unit=idr-network-dns.service --output=cat --grep='Reloading complete' || true) | wc -l"))

          resolver_reloaded = resolver_reloads()
          beta.succeed(
              "mkfifo /tmp/connection.in; (sleep infinity 1<> /tmp/connection.in 2> /dev/null < /dev/null &)",
              "(openssl s_client -quiet -connect '[2001:db8:1::1]:443' -servername ${domain} -CAfile /tmp/ca.pem"
              + " < /tmp/connection.in > /tmp/connection.out 2>&1 &)",
          )
          request_on_connection()
          responses_on_connection(1)

          with subtest("a deployment of a domain and its certificate updates the running Envoy"):
              output = alpha.succeed("/run/booted-system/specialisation/updated/bin/switch-to-configuration test 2>&1", timeout=180)
              reloaded = next(line for line in output.splitlines() if line.startswith("reloading the following units:"))
              assert "client.service" in reloaded and "ingress.service" in reloaded, output
              assert resolver_reloads() == resolver_reloaded + 1
              assert "location: https://${domain}/alive" in beta.succeed(redirect).lower()
              beta.fail(http("192.168.1.1"))
              for http3 in [False, True]:
                  reply = beta.wait_until_succeeds(get("2001:db8:1::1", host="${statusDomain}", path="/", http3=http3), timeout=60)
                  assert reply == "updated", reply
              assert subject("-servername ${statusDomain}") == "subject=CN=status"
              assert alpha.succeed("systemctl list-units --failed --no-legend") == ""
              # The reload found the resolver's new upstream: no lookup failed.
              external = alpha.succeed("curl -fsS --unix-socket /run/idr-envoy-ingress/admin 'http://localhost/stats?filter=^cluster.external.update_failure'")
              assert external.strip() == "cluster.external.update_failure: 0", external
              alpha.succeed(
                  "curl -fsS --unix-socket /run/idr-envoy-ingress/admin http://localhost/clusters | grep -F 'external::[${hosts.beta.address}]:443::'",
                  lookup,
              )
              # The added filter chain leaves Vaultwarden's connection alone.
              request_on_connection()
              responses_on_connection(2)
              assert invocation() == before
              assert envoys() == processes
              # A switch passes over a unit that is reloading when it starts.
              alpha.wait_until_succeeds("! systemctl list-jobs | grep --quiet ingress.service", timeout=60)

          with subtest("a renewed certificate updates the running Envoy"):
              assert subject() == "subject=CN=first", subject()
              # The renewed configuration has no status domain or certificate.
              alpha.succeed("/run/booted-system/specialisation/renewed/bin/switch-to-configuration test", timeout=180)
              beta.fail(redirect)
              retry(lambda _: subject() == "subject=CN=rotated", timeout_seconds=60)
              retry(lambda _: subject_http3() == "subject: CN=rotated", timeout_seconds=60)
              assert subject("-servername ${statusDomain}") == "none"
              alpha.fail(lookup)
              request_on_connection()
              responses_on_connection(3)
              assert "connection: close" not in beta.succeed("cat /tmp/connection.out").lower()
              assert invocation() == before
              assert envoys() == processes

          with subtest("a new session ticket key applies to the running Envoy"):
              resume = (
                "openssl s_client -connect '[2001:db8:1::1]:443' -servername ${domain} -tls1_2 -sess_in /tmp/session"
                + " < /dev/null 2> /dev/null"
            )
              # Secret files are named after their content.
              versioned = "ls /run/idr-envoy-ingress/secrets | grep -E '^secret-[0-9a-f]{16}-[0-9a-f]{16}$'"
              old = set(alpha.succeed(versioned).split())
              beta.succeed(resume.replace("-sess_in", "-sess_out") + " > /dev/null")
              assert "Reused" in beta.succeed(resume), "the ticket was not accepted"
              alpha.succeed("head -c 80 /dev/urandom > /run/mesh-test-secrets/ticket-keys", "systemctl reload ingress.service")
              beta.wait_until_succeeds(resume + " | grep -q '^New'", timeout=30)
              new = set(alpha.succeed(versioned).split())
              # Only the keys' file changed, and the old one is gone.
              assert len(new - old) == 1 and len(old - new) == 1, (old, new)
              assert invocation() == before
              assert envoys() == processes

          with subtest("a changed argument starts a new Envoy that takes over"):
              start_probe("probe")
              start_probe("probe-http3", http3=True)
              alpha.succeed("/run/booted-system/specialisation/arguments/bin/switch-to-configuration test", timeout=180)
              retry(lambda _: envoys() - processes, timeout_seconds=60)
              finish_probe("probe")
              finish_probe("probe-http3")
              assert invocation() == before
              alpha.succeed("pgrep --full -- '--drain-time-s 60'")

          with subtest("an invalid configuration is refused and Envoy keeps serving"):
              current = envoys()
              alpha.fail("/run/booted-system/specialisation/broken/bin/switch-to-configuration test")
              # Reloads that the renewed secret started have finished too.
              alpha.wait_until_succeeds("! systemctl list-jobs | grep --quiet ingress.service", timeout=60)
              assert invocation() == before
              assert envoys() == current
              beta.succeed(get("2001:db8:1::1"), get("2001:db8:1::1", http3=True))
              # Nor did Envoy get the renewed certificate.
              assert subject() == "subject=CN=first", subject()

          def deploy(specialisation):
              return f"/run/booted-system/specialisation/{specialisation}/bin/switch-to-configuration test"

          def reload_failures(pattern):
              return int(alpha.succeed(f"journalctl --unit=ingress.service --output=cat --grep='{pattern}' | wc -l"))

          with subtest("a listener that Envoy refuses fails the deployment, and Envoy keeps serving"):
              alpha.succeed(deploy("arguments"), timeout=180)
              current = envoys()
              alpha.fail(deploy("unbindable"), timeout=180)
              assert reload_failures("Envoy refused: listeners") == 1
              assert invocation() == before
              assert envoys() == current
              beta.succeed(get("2001:db8:1::1"), get("2001:db8:1::1", http3=True))

          with subtest("a new Envoy that fails to start fails the deployment, and the previous one keeps serving"):
              alpha.succeed(deploy("arguments"), timeout=180)
              current = envoys()
              alpha.fail(deploy("failing"), timeout=180)
              assert reload_failures("while starting. The previous one still serves") >= 1
              assert invocation() == before
              # The new Envoy ends a draining one before it fails.
              assert envoys() and envoys() <= current, (envoys(), current)
              beta.succeed(get("2001:db8:1::1"), get("2001:db8:1::1", http3=True))
              # No other Envoy starts, so not even the previous configuration
              # applies until a restart.
              stuck = reload_failures("No other Envoy can start until the service restarts")
              alpha.fail(deploy("arguments"), timeout=180)
              assert reload_failures("No other Envoy can start until the service restarts") > stuck
              alpha.succeed("systemctl restart ingress.service")
              assert invocation() != before
              beta.wait_until_succeeds(get("2001:db8:1::1"), timeout=30)

          with subtest("changing the systemd sandbox drains and restarts the service"):
              previous = invocation()
              old_envoys = envoys()
              namespace = alpha.succeed("systemctl show --property=InvocationID --value idr-mesh-netns@ingress.service")
              alpha.succeed(f"nsenter --mount --target {next(iter(old_envoys))} -- test -s /etc/hostname")
              alpha.succeed(f"systemd-run --no-block --unit=deploy-ingress-sandbox --property=Type=oneshot --property=RemainAfterExit=yes {deploy('sandboxed')}")
              alpha.wait_until_succeeds("curl --silent --unix-socket /run/idr-envoy-ingress/admin http://localhost/server_info | grep '\"state\": \"DRAINING\"'", timeout=60)
              alpha.wait_for_unit("deploy-ingress-sandbox.service", timeout=180)
              assert invocation() != previous
              new_envoys = envoys()
              assert new_envoys and new_envoys.isdisjoint(old_envoys)
              alpha.succeed(f"nsenter --mount --target {next(iter(new_envoys))} -- test ! -s /etc/hostname")
              # The namespace stays, with the key that the backend accepts.
              assert alpha.succeed("systemctl show --property=InvocationID --value idr-mesh-netns@ingress.service") == namespace
              beta.succeed(get("2001:db8:1::1"), get("2001:db8:1::1", http3=True))

          with subtest("a stop lets clients finish first, and closes their connections"):
              alpha.succeed("systemctl stop --no-block ingress.service")
              alpha.wait_until_succeeds("curl --silent --unix-socket /run/idr-envoy-ingress/admin http://localhost/server_info | grep '\"state\": \"DRAINING\"'", timeout=10)
              headers = beta.succeed(get("2001:db8:1::1", options="--http1.1 --dump-header - --output /dev/null"))
              assert "connection: close" in headers.lower(), headers
              alpha.wait_until_succeeds("systemctl show --property=ActiveState --value ingress.service | grep -qx inactive", timeout=30)
              alpha.succeed("systemctl start ingress.service")
        '';
    });
  };
}
