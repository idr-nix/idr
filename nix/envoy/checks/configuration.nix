# How idr.envoy becomes Envoy's files, and which mistakes evaluation refuses.
# Evaluated only.
{
  top,
  lib,
  system,
}: let
  typed = type: {"@type" = "type.googleapis.com/envoy.extensions.${type}";};
  pkgs = top.inputs.nixpkgs.legacyPackages.${system};
  machine = machineWith top.self.modules.nixos.mesh;
  machineWith = network: services:
    (top.inputs.nixpkgs.lib.nixosSystem {
      inherit system;
      specialArgs = {inherit (top) inputs;};
      modules = [
        {
          imports = [network] ++ builtins.attrValues {inherit (top.self.modules.nixos) sops secrets systemd;};
          system.services = services;
        }
      ];
    })
    .config;
  envoy = configuration: {
    imports = [top.self.modules.service.envoy configuration];
    idr.mesh.id = "222222222222";
  };
  service = (machine {proxy = envoy proxy;}).system.services.proxy;
  standalone =
    machineWith {
      imports = [top.self.modules.nixos.network (lib.modules.importApply ../../telemetry/checks/collector.nix {inherit top;})];
      idr.network.namespaces.jobs = {};
    } {
      local = {
        imports = [top.self.modules.service.envoy];
        idr.network.join = "jobs";
        idr.envoy.httpRedirect.enable = true;
      };
      root.imports = [top.self.modules.service.envoy];
    };
  tcpAdmin =
    (machine {
      proxy = envoy {
        idr.envoy.admin.address.socket_address = {
          address = "127.0.0.1";
          port_value = "9901";
        };
      };
    }).system.services.proxy.idr.telemetry.metrics.envoy;
  undeclaredUpstream =
    (machine {
      proxy = envoy {
        idr.envoy.meshClusters.orders = {
          peer = "333333333333";
          port = 8080;
        };
      };
    }).system.services.proxy;
  timedUnit =
    (machine {
      proxy = envoy {
        idr.envoy = {
          applyTimeoutSeconds = 45;
          startupTimeoutSeconds = 110;
        };
      };
    }).systemd.services.proxy;
  file = name: builtins.fromJSON (builtins.unsafeDiscardStringContext service.configData.${name}.source.text);
  failed = config: map (assertion: assertion.message) (lib.filter (assertion: !assertion.assertion) config.assertions);
  manager = {
    name = "envoy.filters.network.http_connection_manager";
    typed_config =
      typed "filters.network.http_connection_manager.v3.HttpConnectionManager"
      // {
        stat_prefix = "http";
        rds.route_config_name = "http";
        http_filters = [
          {
            name = "envoy.filters.http.header_mutation";
            typed_config =
              typed "filters.http.header_mutation.v3.HeaderMutation"
              // {
                mutations = {
                  request_mutations = [
                    {
                      append.header = {
                        key = "authorization";
                        value = "%SECRET(token)%";
                      };
                    }
                  ];
                  formatters = [
                    {
                      name = "envoy.formatter.generic_secret";
                      typed_config =
                        typed "formatter.generic_secret.v3.GenericSecret"
                        // {secret_configs.token.name = "token";};
                    }
                  ];
                };
              };
          }
          {
            # A field without an underscore, in either spelling.
            name = "envoy.filters.http.credential_injector";
            typed_config =
              typed "filters.http.credential_injector.v3.CredentialInjector"
              // {
                credential = {
                  name = "envoy.http.injected_credentials.generic";
                  typed_config = typed "http.injected_credentials.generic.v3.Generic" // {credential.name = "token";};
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
  proxy = {
    # A second module adds to the named chain, beside an unnamed one.
    imports = [
      {
        idr.envoy.resources.listeners = [
          {
            name = "http";
            filter_chains = [
              {
                name = "http";
                transport_socket_connect_timeout = "1s";
              }
              {filters = [manager];}
            ];
          }
        ];
        # An element placed by mkBefore merges like any other.
        idr.envoy.resources.clusters = [
          (lib.mkBefore {name = "ordered";})
          # A name with priorities and conditions merges like any other.
          {
            name = lib.mkIf true (lib.mkMerge [(lib.mkDefault "other") "backend"]);
            type = "STATIC";
          }
          (lib.mkDefault (lib.mkBefore {name = "wrapped";}))
        ];
      }
    ];
    # Opaque data keeps its order and repeats, also under the names of
    # Envoy's own fields.
    idr.envoy.node.metadata = {
      weights = [1 2 1];
      domain_matchers = [1 2 1];
      virtual_hosts = [{name = "a";} {name = "a";}];
      resources.clusters = [{name = "blue";} {name = "blue";}];
      route_config.virtual_hosts = [{name = "a";} {name = "a";}];
      custom_match.typed_config.domain_matchers = [1 1 3];
      # Named like a secret, but data.
      credential.name = "token";
      # Shaped like a secret reference, but data.
      reference = {
        path = "/run/elsewhere";
        group = "elsewhere";
        reloadTarget = "elsewhere.target";
        restartTarget = "elsewhere.target";
      };
    };
    # The admin interface keeps its socket.
    idr.envoy.admin.access_log = [];
    # The statistics that deployments read are allowed by prefix, with their query.
    idr.envoy.admin.allow_paths = [{exact = "/server_info";} {prefix = "/stats";} {exact = "/config_dump";} {exact = "/healthcheck/fail";}];
    idr.envoy.resources.clusters = [
      {
        name = "backend";
        connect_timeout = "1s";
      }
    ];
    idr.envoy.resources = {
      listeners = [
        {
          name = "http";
          address.socket_address = {
            address = "::";
            port_value = 8080;
          };
          filter_chains = [
            {
              name = "http";
              filters = [manager];
            }
          ];
        }
        {
          # A name that looks like a position, and empty names, which are none.
          name = "keys";
          filter_chains = [
            {filters = [manager];}
            {
              name = "#0";
              filters = [manager];
            }
            {
              name = "";
              filters = [manager];
            }
            {
              name = "";
              filters = [manager];
            }
          ];
        }
      ];
      routes = [
        {
          name = "http";
          virtual_hosts = [
            {
              name = "all";
              domains = ["*"];
              # Routes of the same name are different routes.
              routes = [
                {
                  name = "route";
                  match.prefix = "/a";
                  direct_response.status = 200;
                }
                {
                  name = "route";
                  match.prefix = "/b";
                  direct_response.status = 204;
                }
              ];
            }
          ];
        }
      ];
      secrets = [
        {
          name = "token";
          generic_secret.secret.inline_string = "public-test-token";
        }
        {
          # A file that Nix writes is a path.
          name = "bundle";
          validation_context.trusted_ca.filename = pkgs.writeText "bundle.pem" "";
        }
      ];
    };
  };
  # A matcher that leads to a filter chain that the listener lacks, by the
  # value that Envoy uses rather than the action's label.
  missing =
    (machine {
      proxy = envoy {
        idr.envoy.resources.listeners = [
          {
            name = "http";
            address.socket_address = {
              address = "::";
              port_value = 8080;
            };
            filter_chain_matcher.matcher_tree = {
              input = {
                name = "source-ip";
                typed_config = typed "matching.common_inputs.network.v3.DirectSourceIPInput";
              };
              custom_match = {
                name = "sources";
                typed_config = {
                  "@type" = "type.googleapis.com/xds.type.matcher.v3.IPMatcher";
                  range_matchers = [
                    {
                      ranges = [
                        {
                          address_prefix = "::";
                          prefix_len = 0;
                        }
                      ];
                      on_match.action = {
                        name = "present";
                        typed_config = {
                          "@type" = "type.googleapis.com/google.protobuf.StringValue";
                          value = "absent";
                        };
                      };
                    }
                  ];
                };
              };
            };
            filter_chains = [
              {
                name = "present";
                filters = [manager];
              }
            ];
          }
        ];
      };
    })
    .system
    .services
    .proxy;
  # An application's ingress module, imported by another ingress.
  misdirected =
    (machine {
      app = {
        imports = [top.self.modules.service.envoy-gateways];
        idr.mesh.id = "333333333333";
        process.argv = ["true"];
        idr.envoy.gateways.public = {
          id = "444444444444";
          psk.exec = "printf %s public-test-psk";
          ingress = {};
        };
      };
    })
    .system
    .services;
  # Route tables or secrets whose names Envoy's statistics spell the same.
  sameStatistics =
    (machine {
      proxy = envoy {
        idr.envoy.resources.secrets = [
          {
            name = "tls:api";
            generic_secret.secret.inline_string = "a";
          }
          {
            name = "tls_api";
            generic_secret.secret.inline_string = "b";
          }
        ];
      };
    })
    .system
    .services
    .proxy;
  # A route that turns on an authorization filter, served by connection
  # managers with the given HTTP filters and upgrades.
  guarded = filters: upgrades: perFilter:
    (machine {
      proxy = envoy {
        idr.envoy.resources = {
          listeners = [
            {
              name = "guarded";
              address.socket_address = {
                address = "::";
                port_value = 8080;
              };
              filter_chains = [
                {
                  name = "plain";
                  filters = [
                    {
                      name = "envoy.filters.network.http_connection_manager";
                      typed_config =
                        typed "filters.network.http_connection_manager.v3.HttpConnectionManager"
                        // {
                          stat_prefix = "guarded";
                          rds.route_config_name = "guarded";
                          http_filters =
                            map (name: {
                              inherit name;
                              disabled = true;
                              typed_config = typed "filters.http.ext_authz.v3.ExtAuthz";
                            })
                            filters
                            ++ [
                              {
                                name = "envoy.filters.http.router";
                                typed_config = typed "filters.http.router.v3.Router";
                              }
                            ];
                          upgrade_configs = upgrades;
                        };
                    }
                  ];
                }
              ];
            }
          ];
          routes = [
            {
              name = "guarded";
              virtual_hosts = [
                {
                  name = "app";
                  domains = ["*"];
                  routes = [
                    {
                      match.prefix = "/";
                      direct_response.status = 200;
                      typed_per_filter_config = perFilter;
                    }
                  ];
                }
              ];
            }
          ];
        };
      };
    })
    .system
    .services
    .proxy;
  authz = "envoy.filters.http.ext_authz";
  enabling.${authz} = typed "filters.http.ext_authz.v3.ExtAuthzPerRoute" // {check_settings = {};};
  disabling.${authz} = typed "filters.http.ext_authz.v3.ExtAuthzPerRoute" // {disabled = true;};
  wrapped = optional: {
    ${authz} = {
      "@type" = "type.googleapis.com/envoy.config.route.v3.FilterConfig";
      is_optional = optional;
      config = enabling.${authz};
    };
  };
  unguardedFailures = filters: upgrades: perFilter: lib.filter (lib.hasInfix "which Envoy then skips") (failed (guarded filters upgrades perFilter));
  upgradeWithoutAuthz = {
    upgrade_type = "websocket";
    filters = [
      {
        name = "envoy.filters.http.router";
        typed_config = typed "filters.http.router.v3.Router";
      }
    ];
  };
  # A SOPS secret written among Envoy's resources, whose changes a deployment
  # reloads Envoy for and waits for.
  sopsReload =
    (machine {
      proxy = envoy {
        idr.envoy.resources.secrets = [
          {
            name = "token";
            generic_secret.secret = {
              sopsFile = ../../testing/fixtures/runtime-secrets/initial.enc.json;
              format = "json";
              key = "api_token";
            };
          }
        ];
      };
    })
    .systemd
    .services
    .proxy
    .reloadTriggers;
  # Mentions of one certificate, as declarations with their own recipients
  # and as its file, are one certificate.
  certificates = definitions:
    (lib.evalModules {
      modules =
        [{options.certificates = lib.mkOption {type = top.idr-lib.types.certificates;};}]
        ++ map (definition: {certificates = definition;}) definitions;
    })
    .config
    .certificates;
  mentioned = certificates [
    [
      {
        name = "shared";
        sopsFile = ./configuration.nix;
        recipientMachines = ["first"];
      }
    ]
    [
      {
        name = "shared";
        sopsFile = ./configuration.nix;
        recipientMachines = ["second"];
      }
    ]
    {shared = ./configuration.nix;}
  ];
  conflicting = certificates [
    {
      shared = {
        name = "shared";
        sopsFile = ./configuration.nix;
        recipientMachines = [];
      };
    }
    {shared = ./evaluation.nix;}
  ];
  # A listener in static_resources.
  staticListener =
    (machine {
      proxy = envoy {
        idr.envoy.static_resources.listeners = [{name = "static";}];
      };
    })
    .system
    .services
    .proxy;
  # Fields that idr reads, in lowerCamelCase.
  camelCase =
    (machine {
      proxy = envoy {
        idr.envoy.admin.address.socketAddress = {
          address = "::1";
          port_value = 9901;
        };
        idr.envoy.resources.listeners = [
          {
            name = "camel";
            filterChains = [];
            metadata.filterChains = "data";
            # A key of a JSON log format, which is data.
            access_log = [{typed_config.log_format.json_format.routeConfig = "%ROUTE_NAME%";}];
          }
        ];
      };
    })
    .system
    .services
    .proxy;
  # An empty list allows every admin path.
  allPaths =
    (machine {
      proxy = envoy {idr.envoy.admin.allow_paths = [];};
    })
    .system
    .services
    .proxy;
  # Admin paths that allow /stats only without a query.
  exactStats =
    (machine {
      proxy = envoy {
        idr.envoy.admin.allow_paths = [{exact = "/server_info";} {exact = "/stats";} {exact = "/config_dump";} {exact = "/healthcheck/fail";}];
      };
    })
    .system
    .services
    .proxy;
  # A gateway secret whose input is a path on the application's machine.
  localInput =
    (machine {
      app = {config, ...}: {
        imports = [top.self.modules.service.envoy-gateways];
        idr.mesh.id = "333333333333";
        process.argv = ["true"];
        idr.secrets.token.exec = "printf %s public-test-token";
        idr.envoy.gateways.outbound = {
          id = "555555555555";
          psk.exec = "printf %s public-test-psk";
          egress.secrets.header = {
            template = "Bearer $TOKEN";
            secrets.TOKEN = {
              template = "$RAW";
              secrets.RAW = config.idr.secrets.token;
            };
          };
        };
      };
    })
    .system
    .services
    .app;
  wrongIngress =
    (machine {
      proxy = {
        imports = [(envoy {}) misdirected.app.idr.envoy.gateways.public.module];
      };
    })
    .system
    .services
    .proxy;
  # Two applications of an egress, which define their filter chains in
  # idr.envoy.gateways.outbound.egress.envoy: A's are named freely, with sources that are empty,
  # null, a single range or another one, and A and B share chains; the
  # egress defines the listeners, its own chain, and listeners that
  # evaluation refuses.
  direct = {
    name = "envoy.filters.network.direct_response";
    typed_config = typed "filters.network.direct_response.v3.Config";
  };
  withFilters = chain: {filters = [direct];} // chain;
  # A machine with a mesh, whose services have a prefix.
  meshEnabled.idr.mesh = {
    enable = true;
    etcd.main.password = {
      path = "/run/test-secrets/mesh";
      group = "root";
      restartTarget = "mesh-password.target";
      reloadTarget = "mesh-password.target";
    };
  };
  meshMachine = meshMachineWithPrefix "fdb4:cb46:0ef1";
  meshMachineWithPrefix = meshMachineWith {};
  meshMachineWith = extra: ipv6Prefix: services:
    (top.inputs.nixpkgs.lib.nixosSystem {
      inherit system;
      specialArgs = {inherit (top) inputs;};
      modules = [
        extra
        {
          imports = builtins.attrValues {inherit (top.self.modules.nixos) mesh sops secrets systemd;};
          idr.mesh.etcd.main = {
            inherit ipv6Prefix;
            endpoint = "http://localhost:2379";
          };
          system.services = services;
        }
      ];
    })
    .config;
  forwardWorker = name: egress: (meshMachine {${name} = proxyClient egress;}).system.services.${name};
  proxyClient = egress: {
    imports = [top.self.modules.service.envoy-gateways];
    idr.mesh.id = "333333333333";
    process.argv = ["true"];
    idr.envoy.gateways.outbound = proxyPeer // {egress = {listeners = [];} // egress;};
  };
  bypass = fromService: let
    routes.direct.destinations = ["0.0.0.0/0"];
    host =
      meshMachineWith {
        imports = [meshEnabled];
        idr.network.physical.enable = false;
        idr.network.namespaces.worker.links.root.routes = lib.mkIf (!fromService) routes;
      } "fdb4:cb46:0ef1" {
        worker = proxyClient {forwardProxy.allowPublic = true;};
        helper.idr.network = {
          join = "worker";
          links.physical.routes = lib.mkIf fromService routes;
        };
      };
  in
    lib.any (lib.hasInfix "no direct routes") (failed host.system.services.worker);
  proxyPeer = {
    id = "222222222222";
    psk.exec = "printf %s public-test-psk";
  };
  forwardClient = name: policy:
    (forwardWorker name {forwardProxy = policy;}).idr.envoy.gateways.outbound.module;
  forwardGatewayFor = {
    id ? proxyPeer.id,
    port ? 3128,
    clients,
    gateway ? {},
    machine ? {},
  }:
    (meshMachineWith machine "fdb4:cb46:0ef1" {
      proxy = {
        imports = [top.self.modules.service.envoy gateway] ++ clients;
        idr.mesh.id = id;
        idr.envoy.caSecret = lib.mkDefault {
          path = "/run/test-secrets/egress-ca";
          group = "root";
          reloadTarget = "test-secrets.target";
          restartTarget = "test-secrets.target";
        };
        idr.forwardProxy = {
          enable = true;
          inherit port;
        };
      };
    }).system.services.proxy;
  forwardGateway = clients: forwardGatewayFor {inherit clients;};
  unresolvedHosts = gateway:
    lib.filter (lib.hasInfix "DNS upstream") (failed (forwardGatewayFor {
      machine = meshEnabled;
      clients = [(forwardWorker "worker" {hosts = ["auth.example.test:443" "192.0.2.7:8443"];}).idr.envoy.gateways.outbound.module];
      gateway = {
        imports = [gateway];
        idr.network.dns.upstream = null;
      };
    }));
  grant = forwardClient "worker" {hostnames = ["api.example.test"];};
  forwardReplica = forwardClient "replica" {hostnames = ["API.example.test"];};
  differentGrant = forwardClient "replica" {hostnames = ["other.example.test"];};
  conflictingModes = forwardClient "worker" {
    allowPublic = true;
    hostnames = ["api.example.test"];
  };
  publicGrant = {
    allowPublic = true;
    tls = false;
  };
  partnerGrant = {
    port = 4242;
    hostnames = ["API.partner.example.test"];
    allowHttp = true;
    tls = false;
    envoy = {
      # Envoy's own fields, beside those that the proxy sets.
      httpConnectionManager = {
        stream_idle_timeout = "30s";
        http_protocol_options.enable_trailers = true;
      };
      dnsCache.dns_refresh_rate = "30s";
      cluster = {
        connect_timeout = "3s";
        per_connection_buffer_limit_bytes = 8192;
      };
    };
  };
  multiEgress = {
    forwardProxies = {
      webhooks = publicGrant;
      partner = partnerGrant;
    };
  };
  multiWorker = forwardWorker "worker" multiEgress;
  multiReplica = forwardWorker "replica" (lib.recursiveUpdate multiEgress {
    forwardProxies.partner.hostnames = ["api.partner.example.test"];
  });
  partialReplica = forwardWorker "replica" {
    forwardProxies.webhooks = publicGrant;
  };
  namedProxies = multiWorker.idr.envoy.gateways.outbound.egress.forwardProxies;
  workerId = multiWorker.idr.mesh.id;
  multiGateway = forwardGateway [multiWorker.idr.envoy.gateways.outbound.module multiReplica.idr.envoy.gateways.outbound.module];
  conflictingProxyReplica = forwardGateway [multiWorker.idr.envoy.gateways.outbound.module partialReplica.idr.envoy.gateways.outbound.module];
  proxyPolicies = multiGateway.idr.forwardProxy.clients.${workerId};
  proxyListeners = lib.listToAttrs (map (listener: lib.nameValuePair listener.name listener) multiGateway.idr.envoy.resources.listeners);
  proxyClusters = lib.listToAttrs (map (cluster: lib.nameValuePair cluster.name cluster) multiGateway.idr.envoy.resources.clusters);
  publicListenerName = "idr-forward-proxy";
  partnerListenerName = "idr-forward-proxy-${toString partnerGrant.port}";
  publicClusterName = "${publicListenerName}-${workerId}";
  partnerClusterName = "${partnerListenerName}-${workerId}";
  partnerListener = proxyListeners.${partnerListenerName};
  partnerChain = lib.head partnerListener.filter_chains;
  partnerManager = (lib.head partnerChain.filters).typed_config;
  staticEgress = "static-egress";
  staticPort = 9090;
  staticManager = lib.recursiveUpdate manager {
    typed_config = {
      http_filters = [(lib.last manager.typed_config.http_filters)];
      upgrade_configs = [{upgrade_type = "CONNECT";}];
    };
  };
  staticClient = selected:
    (meshMachine {
      app = {
        imports = [
          (egressApp "444444444444" {
            ${staticEgress} = [
              {
                name = "static";
                filters = [staticManager];
              }
            ];
          })
        ];
        idr.envoy.gateways.outbound.id = lib.mkForce proxyPeer.id;
        idr.envoy.gateways.outbound.egress.listeners = lib.mkForce (lib.optional selected staticEgress);
        idr.envoy.gateways.outbound.egress.coraza = lib.mkIf selected {crs = false;};
      };
    }).system.services.app.idr.envoy.gateways.outbound.module;
  publishedListener = {
    name = "published";
    address.socket_address = {
      address = "::";
      port_value = 8084;
    };
    additional_addresses = [
      {
        address.socket_address = {
          address = "::";
          port_value = 8081;
        };
      }
    ];
    filter_chains = [(withFilters {filter_chain_match.transport_protocol = "raw_buffer";})];
  };
  sharedGateway = {
    idr.envoy = {
      httpRedirect.enable = true;
      resources.listeners = [
        publishedListener
        {
          name = staticEgress;
          address.socket_address = {
            address = "::";
            port_value = staticPort;
          };
        }
      ];
    };
    idr.network.links.physical.publish.ingress = {
      proto = "tcp";
      sources = top.idr-lib.allNetworks;
      port = {
        from = 8080;
        to = 8082;
      };
    };
  };
  combinedGateway = forwardGatewayFor {
    clients = [multiWorker.idr.envoy.gateways.outbound.module (staticClient true)];
    gateway = sharedGateway;
  };
  combinedListeners =
    lib.listToAttrs (map (listener: lib.nameValuePair listener.name listener)
      (builtins.fromJSON (builtins.unsafeDiscardStringContext combinedGateway.configData."xds/listeners/lds.json".source.text)).resources);
  publishedProxies = forwardGatewayFor {
    clients = [multiWorker.idr.envoy.gateways.outbound.module (staticClient false)];
    gateway = {
      imports = [sharedGateway];
      idr.network.links.physical.publish = {
        partner = {
          proto = "tcp";
          sources = top.idr-lib.allNetworks;
          port = {
            from = partnerGrant.port - 1;
            to = partnerGrant.port + 1;
          };
        };
        static = {
          proto = "tcp";
          sources = top.idr-lib.allNetworks;
          port = staticPort;
        };
      };
    };
  };
  wrongProxyGateway = forwardGatewayFor {
    id = "666666666666";
    clients = [multiWorker.idr.envoy.gateways.outbound.module];
  };
  wrongProxyPort = forwardGatewayFor {
    inherit (partnerGrant) port;
    clients = [grant];
  };
  duplicateProxy = forwardWorker "worker" {
    forwardProxies = {
      webhooks = publicGrant;
      partner = publicGrant;
    };
  };
  legacyProxyConflict = forwardWorker "worker" {
    forwardProxy.allowPublic = true;
    forwardProxies.webhooks = publicGrant;
  };
  refusedProxyField = group: field: value: let
    worker = forwardWorker "worker" {
      forwardProxies.webhooks =
        publicGrant
        // {envoy.${group}.${field} = value;};
    };
  in
    !(builtins.tryEval (builtins.deepSeq worker.idr.envoy.gateways.outbound.egress.forwardProxies.webhooks.envoy.${group} true)).success;
  destinationManager = gateway:
    (lib.head (lib.head (lib.head gateway.idr.envoy.resources.listeners).filter_chains).filters).typed_config;
  destinationRoutes = gateway: lib.filter (route: route ? route) (lib.head (destinationManager gateway).route_config.virtual_hosts).routes;
  authorityValues = route:
    map (header:
      if header.string_match ? exact
      then header.string_match.exact
      else header.string_match.safe_regex.regex)
    (lib.filter (header: header.name == ":authority") route.match.headers);
  connectAuthorities = gateway: lib.concatMap authorityValues (lib.filter (route: route.match ? connect_matcher) (destinationRoutes gateway));
  httpAuthorities = gateway: lib.concatMap authorityValues (lib.filter (route: route.match ? prefix) (destinationRoutes gateway));
  internetPorts = gateway: map (entry: entry.port) (top.idr-lib.enabledValues gateway.idr.network.links.physical.routes);
  customPortGrant = forwardClient "worker" {
    allowPublic = true;
    ports = [8443 9443];
  };
  customPortGateway = forwardGateway [customPortGrant];
  allPortsGrant = forwardClient "worker" {
    allowPublic = true;
    allPorts = true;
  };
  allPortsGateway = forwardGateway [allPortsGrant];
  namedPortGrant = forwardClient "worker" {
    # A root's trailing dot must not end up in the authorities.
    hostnames = ["api.example.test."];
    allowHttp = true;
    ports = [8443];
  };
  namedPortGateway = forwardGateway [namedPortGrant];
  hostnameAllPorts = forwardClient "worker" {
    hostnames = ["api.example.test"];
    allowHttp = true;
    allPorts = true;
  };
  hostnameAllPortsGateway = forwardGateway [hostnameAllPorts];
  duplicateDestinationPorts = forwardClient "worker" {
    allowPublic = true;
    ports = [8443 8443];
  };
  blockedGateway = forwardGatewayFor {
    clients = [grant];
    gateway.idr.forwardProxy.blockedDestinations = ["203.0.113.10" "2001:db8:42::/48"];
  };
  # Decrypting grants: one by hostname with the client's Coraza policy, and one
  # for any name that passes undecryptable tunnels through.
  tlsWorker = forwardWorker "worker" {
    forwardProxies = {
      inspected = {
        hostnames = ["api.example.test" "certificate-signer"];
      };
      decrypted = {
        port = 4343;
        allowPublic = true;
        tlsPassthrough = true;
      };
    };
    coraza = {
      mode = "block";
      crs = false;
    };
  };
  tlsGateway = forwardGateway [tlsWorker.idr.envoy.gateways.outbound.module];
  tlsFile = name: builtins.fromJSON (builtins.unsafeDiscardStringContext tlsGateway.configData.${name}.source.text);
  tlsIssued = (tlsFile "certificates.json").issued;
  tlsListeners = lib.listToAttrs (map (listener: lib.nameValuePair listener.name listener) (tlsFile "xds/listeners/lds.json").resources);
  tlsClusters = map (cluster: cluster.name) (tlsFile "xds/clusters/cds.json").resources;
  inspectedName = "idr-forward-proxy-${tlsWorker.idr.mesh.id}";
  decryptedName = "idr-forward-proxy-4343-${tlsWorker.idr.mesh.id}";
  tlsChain = name: lib.head tlsListeners."${name}-tls".filter_chains;
  tlsFilters = name: map (filter: filter.name) (lib.head (tlsChain name).filters).typed_config.http_filters;
  outerManager = name: listener:
    (lib.head (lib.findFirst (chain: chain.name == name) null tlsListeners.${listener}.filter_chains).filters).typed_config;
  outerRoute = name: listener:
    lib.findFirst (route: route.match ? connect_matcher) null
    (lib.head (outerManager name listener).route_config.virtual_hosts).routes;
  connectFilters = manager: map (filter: filter.name) (lib.findFirst (upgrade: upgrade.upgrade_type == "CONNECT") null manager.upgrade_configs).filters;
  tlsWithoutCa = forwardGatewayFor {
    clients = [tlsWorker.idr.envoy.gateways.outbound.module];
    gateway.idr.envoy.caSecret = null;
  };
  passthroughWithoutTls = forwardClient "worker" {
    hostnames = ["api.example.test"];
    tls = false;
    tlsPassthrough = true;
  };
  # One gateway per address, as evaluation stops at the first bad one.
  invalidBlocked = destination:
    forwardGatewayFor {
      clients = [grant];
      gateway.idr.forwardProxy.blockedDestinations = [destination];
    };
  egressApp = id: listeners: {
    imports = [top.self.modules.service.envoy-gateways];
    idr.mesh.id = id;
    process.argv = ["true"];
    idr.envoy.gateways.outbound = {
      id = "555555555555";
      psk.exec = "printf %s public-test-psk";
      egress.listeners = lib.attrNames listeners;
      egress.envoy.resources.listeners =
        lib.mapAttrsToList (name: chains: {
          inherit name;
          filter_chains = map withFilters chains;
        })
        listeners;
    };
  };
  # Policies require both a selected gateway and an HTTP attachment there.
  mentionsCoraza = text: message: lib.hasInfix "coraza" (lib.toLower message) && lib.hasInfix text message;
  # The matching route has identical contents in all three definitions.
  # Module priorities decide its owner, even when the whole vhost is equal.
  ownershipRoutes = domain: [
    {
      name = "http";
      virtual_hosts = [
        {
          name = "orders";
          domains = [domain];
          routes = [
            {
              match.prefix = "/";
              direct_response.status = 200;
            }
          ];
        }
      ];
    }
  ];
  owner = id: settings: {
    imports = [top.self.modules.service.envoy-gateways];
    idr.mesh.id = id;
    process.argv = ["true"];
    idr.envoy.gateways.public = {
      id = "555555555555";
      psk.exec = "printf %s public-test-psk";
      ingress = settings;
    };
  };
  routeOwners =
    (meshMachine {
      first = owner "333333333333" {
        coraza = {};
        envoy.resources.routes = lib.mkDefault (ownershipRoutes "first.test");
      };
      second = owner "444444444444" {envoy.resources.routes = ownershipRoutes "second.test";};
    }).system.services;
  shadowedIngress = fromRole: let
    routerOnly = lib.recursiveUpdate manager {typed_config.http_filters = [(lib.last manager.typed_config.http_filters)];};
    domain =
      if fromRole
      then "first.test"
      else "second.test";
    ingress =
      (meshMachine {
        ingress = {
          imports = [routeOwners.first.idr.envoy.gateways.public.module] ++ lib.optional (!fromRole) routeOwners.second.idr.envoy.gateways.public.module;
          idr.mesh.id = "555555555555";
          idr.envoy.httpRedirect.enable = false;
          idr.envoy.resources = {
            routes = lib.mkIf fromRole (ownershipRoutes domain);
            listeners = [
              {
                name = "http";
                address.socket_address = {
                  address = "::";
                  port_value = 8000;
                };
                filter_chains = [{filters = [routerOnly];}];
              }
            ];
          };
        };
      }).system.services.ingress;
    routeFile = lib.head (lib.filter (lib.hasPrefix "xds/routes/") (lib.attrNames ingress.configData));
    table = lib.head (builtins.fromJSON ingress.configData.${routeFile}.source.text).resources;
    host = lib.head table.virtual_hosts;
  in
    host.domains
    == [domain]
    && !(((lib.head host.routes).typed_per_filter_config or {}) ? "idr.coraza.ingress")
    && lib.any (mentionsCoraza "333333333333") (failed ingress);
  # Replicas export fully evaluated policies. Re-importing the same ordered
  # SecLang rules from another machine must never double their rule IDs.
  replicaPolicy = {
    crs = false;
    beforeCRS = ["SecAction \"id:101,phase:1,pass,nolog\""];
    afterCRS = ["SecAction \"id:102,phase:2,pass,nolog\""];
  };
  replica = unit: policy:
    (meshMachine {
      ${unit} = {
        imports = [
          (owner "333333333333" {
            coraza = policy;
            # Both replicas contribute the same (unnamed) route.
            envoy.resources.routes = [
              {
                name = "http";
                virtual_hosts = [
                  {
                    name = "orders";
                    routes = [
                      {
                        match.prefix = "/";
                        direct_response.status = 200;
                      }
                    ];
                  }
                ];
              }
            ];
          })
        ];
        idr.envoy.gateways.public.egress.coraza = policy;
      };
    }).system.services.${
      unit
    };
  replicaGateway = secondPolicy: let
    first = replica "first" replicaPolicy;
    second = replica "second" secondPolicy;
  in
    (meshMachine {
      gateway = {
        imports = map (app: app.idr.envoy.gateways.public.module) [first second];
        idr.mesh.id = "555555555555";
        idr.envoy.httpRedirect.enable = false;
        idr.envoy.resources = {
          routes = [
            {
              name = "http";
              virtual_hosts = [
                {
                  name = "orders";
                  domains = ["*"];
                }
              ];
            }
          ];
          listeners = [
            {
              name = "http";
              address.socket_address = {
                address = "::";
                port_value = 8000;
              };
              filter_chains = [
                {
                  name = "callers";
                  filter_chain_match.direct_source_prefix_ranges = [(top.idr-lib.envoySourceRange first.idr.mesh)];
                  filters = [(lib.recursiveUpdate manager {typed_config.http_filters = [(lib.last manager.typed_config.http_filters)];})];
                }
              ];
            }
          ];
        };
      };
    }).system.services.gateway;
  agreeing = replicaGateway replicaPolicy;
  replicaPolicies = lib.attrValues agreeing.idr.coraza.policies;
  bufferedRoute = limits:
    (machine {
      proxy = envoy {
        idr.envoy = {
          coraza.routes.http.orders.upload.requestBodyLimit = 65536;
          resources = {
            listeners = [
              {
                name = "small";
                address.socket_address = {
                  address = "::";
                  port_value = 8000;
                };
                per_connection_buffer_limit_bytes = 32768;
                filter_chains = [{filters = [(lib.recursiveUpdate manager {typed_config.http_filters = [(lib.last manager.typed_config.http_filters)];})];}];
              }
            ];
            routes = [
              {
                name = "http";
                virtual_hosts = [
                  {
                    name = "orders";
                    domains = ["*"];
                    routes = [
                      ({
                          name = "upload";
                          match.prefix = "/";
                          direct_response.status = 200;
                        }
                        // limits)
                    ];
                  }
                ];
              }
            ];
          };
        };
      };
    }).system.services.proxy;
  smallBuffer = limits: lib.any (mentionsCoraza "small") (failed (bufferedRoute limits));
  tcpClient = conditions:
    (meshMachine {
      app = {
        imports = [
          (egressApp "333333333333" {
            tcp = [
              {
                name = "tcp";
                filter_chain_match = conditions;
              }
            ];
          })
        ];
        idr.envoy.gateways.outbound.egress.coraza = {};
      };
    }).system.services.app;
  tcpEgress = tcpMatch: httpMatch:
    (meshMachine {
      egress = {
        imports = [(tcpClient tcpMatch).idr.envoy.gateways.outbound.module];
        idr.mesh.id = "555555555555";
        idr.envoy.resources.listeners = [
          {
            name = "tcp";
            address.socket_address = {
              address = "::";
              port_value = 8000;
            };
            filter_chains = lib.optional (httpMatch != null) {
              name = "http";
              filters = [manager];
              filter_chain_match =
                httpMatch
                // {
                  direct_source_prefix_ranges = [
                    {
                      address_prefix = "::";
                      prefix_len = 0;
                    }
                  ];
                };
            };
          }
        ];
      };
    }).system.services.egress;
  # Where their source ranges overlap, the L4 chain can cover all of an
  # HTTP chain's names and destinations, or just some of them.
  domainMatch = {
    server_names = ["*.example.com"];
    prefix_ranges = [
      {
        address_prefix = "fdb4:cb46:ef1:5555::";
        prefix_len = 64;
      }
    ];
  };
  apiMatch = {
    server_names = ["api.example.com"];
    prefix_ranges = [
      {
        address_prefix = "fdb4:cb46:ef1:5555:5555:5555::";
        prefix_len = 96;
      }
    ];
  };
  refused = tcpMatch: httpMatch: lib.any (mentionsCoraza "333333333333") (failed (tcpEgress tcpMatch httpMatch));
  named = name: server: {
    inherit name;
    filter_chain_match.server_names = [server];
  };
  wider = {
    address_prefix = "fd00::";
    prefix_len = 16;
  };
  apps = meshMachine {
    a = egressApp "333333333333" {
      http = [
        (named "plain" "a.test")
        (named "333333333333-api" "b.test")
        {
          name = "empty";
          filter_chain_match = {
            direct_source_prefix_ranges = [];
            server_names = ["c.test"];
          };
        }
        {
          name = "null";
          filter_chain_match = {
            direct_source_prefix_ranges = null;
            server_names = ["d.test"];
          };
        }
        {
          name = "object";
          filter_chain_match = {
            direct_source_prefix_ranges = rangeOf "a";
            server_names = ["e.test"];
          };
        }
        {
          name = "nullmatch";
          filter_chain_match = null;
        }
        {
          name = "own";
          filter_chain_match.direct_source_prefix_ranges = [wider];
        }
        (named "shared" "s.test")
        # Sources that Envoy would not take.
        {
          name = "nullrange";
          filter_chain_match = {
            direct_source_prefix_ranges = [null];
            server_names = ["n.test"];
          };
        }
        {
          name = "camelrange";
          filter_chain_match.direct_source_prefix_ranges = [
            {
              address_prefix = "fd00::";
              prefixLen = 64;
            }
          ];
        }
        # One chain in two pieces, whose sources one names.
        {
          name = "pieces";
          filter_chain_match.direct_source_prefix_ranges = [wider];
        }
        (named "pieces" "p.test")
        {
          name = "mixed";
          filter_chain_match = {
            direct_source_prefix_ranges = [wider];
            server_names = ["m.test"];
          };
        }
      ];
      https = [
        (named "a" "a.test")
        {
          name = "b";
          filter_chain_match.transport_protocol = "tls";
        }
        (named "c" "*.test")
      ];
      protocols = [
        {
          name = "h2";
          filter_chain_match.application_protocols = ["h2"];
        }
        {
          name = "h1";
          filter_chain_match.application_protocols = ["http/1.1"];
        }
      ];
      same = [(named "x" "x.test") (named "y" "x.test")];
      # Equal ranges, spelled apart; enum values as numbers and a literal ANY.
      edge = [
        {
          name = "dup1";
          filter_chain_match = {
            direct_source_prefix_ranges = [
              {
                address_prefix = "fd00:0::";
                prefix_len = 64;
              }
            ];
            server_names = ["t.test"];
          };
        }
        {
          name = "dup2";
          filter_chain_match = {
            direct_source_prefix_ranges = [
              {
                address_prefix = "fd00::1";
                prefix_len = 64;
              }
            ];
            server_names = ["t.test"];
          };
        }
        {
          name = "external";
          filter_chain_match.source_type = 2;
        }
        (named "any" "ANY")
        {
          name = "camel";
          filter_chain_match.sourcePorts = [443];
        }
      ];
      suffix = [
        {
          name = "s";
          filter_chain_match.suffix_len = 8;
        }
      ];
      anonymous = [{filter_chain_match.server_names = ["z.test"];}];
      nulled = [{name = "n";}];
      matched = [{name = "m";}];
    };
    b = egressApp "444444444444" {
      http = [(named "shared" "s.test") (named "mixed" "m.test")];
    };
  };
  rangeOf = app: top.idr-lib.envoySourceRange apps.system.services.${app}.idr.mesh;
  sourced =
    (meshMachine {
      egress = {
        imports = map (app: apps.system.services.${app}.idr.envoy.gateways.outbound.module) ["a" "b"];
        idr.mesh.id = "555555555555";
        idr.envoy.resources.listeners =
          lib.imap0 (port: name: {
            inherit name;
            address.socket_address = {
              address = "::";
              port_value = 8000 + port;
            };
          }) ["http" "https" "protocols" "same" "edge" "suffix" "anonymous" "nulled" "matched" "chainless" "discovered"]
          ++ [
            {
              name = "http";
              filter_chains = [
                (withFilters {name = "nobody";})
                (withFilters {
                  name = "egress";
                  filter_chain_match = {
                    direct_source_prefix_ranges = [wider];
                    server_names = ["egress.test"];
                  };
                })
              ];
            }
            {
              name = "protocols";
              default_filter_chain = {};
            }
            {
              name = "nulled";
              default_filter_chain = null;
            }
            {
              name = "matched";
              filter_chain_matcher.on_no_match.action.name = "m";
            }
            {
              name = "chainless";
              listener_filters = [];
            }
            {
              name = "discovered";
              fcds_config = null;
            }
          ];
      };
    })
    .system
    .services
    .egress;
  sourcedListeners =
    lib.listToAttrs (map (listener: lib.nameValuePair listener.name listener)
      (builtins.fromJSON (builtins.unsafeDiscardStringContext sourced.configData."xds/listeners/lds.json".source.text)).resources);
  # The matcher of a listener's branch for a source range.
  # Ranges as the matcher writes them, normalised.
  normalised = {
    a = "fdb4:cb46:ef1:3333:3333:3333:0:0";
    b = "fdb4:cb46:ef1:4444:4444:4444:0:0";
    wider = "fd00:0:0:0:0:0:0:0";
  };
  branch = listener: address: (lib.findFirst (matcher: lib.any (range: range.address_prefix == address) matcher.ranges) {on_match = null;} sourcedListeners.${listener}.filter_chain_matcher.matcher_tree.custom_match.typed_config.range_matchers).on_match;
  domainsOf = matcher: lib.sort (a: b: a < b) (lib.concatMap (domain: domain.domains) matcher.matcher_tree.custom_match.typed_config.domain_matchers);
  sharingFailures = lib.concatStringsSep "\n" (failed sourced);
  manager' = (lib.head (lib.head (lib.head (file "xds/listeners/lds.json").resources).filter_chains).filters).typed_config;
  formatter = (lib.head (lib.head manager'.http_filters).typed_config.mutations.formatters).typed_config;
  hosts = (lib.head (file (lib.head (lib.attrNames (lib.filterAttrs (name: _: lib.hasPrefix "xds/routes/" name) service.configData)))).resources).virtual_hosts;
  bundle = lib.findFirst (secret: secret.name == "bundle") null (file "validate.json").static_resources.secrets;
in
  import ./gateways.nix {inherit lib top meshMachine meshMachineWithPrefix forwardGatewayFor failed;}
  && lib.assertMsg (let
    inherit (standalone.systemd) services;
    inherit (standalone.system.services) local root;
  in
    !local.idr.mesh.enable
    && !root.idr.mesh.enable
    && failed local == []
    && failed root == []
    && services.local.serviceConfig.NetworkNamespacePath == "/run/idr-network/namespaces/jobs/namespace"
    && local.configData.metrics.text == "local"
    && root.configData.metrics.text == "root"
    && local.idr.telemetry.metrics.envoy.file == "/run/idr-envoy-local/envoy.prom"
    && root.idr.telemetry.metrics.envoy.file == "/run/idr-envoy-root/envoy.prom"
    && !(services ? local-metrics || services ? root-metrics)) "Standalone Envoys collect their own metrics in the network namespace they serve."
  && lib.assertMsg ((file "envoy.json").node.metadata.weights == [1 2 1]) "Opaque lists must keep their order and repeated elements."
  && lib.assertMsg (refused {} null && refused {} {} && refused domainMatch apiMatch) "An egress must identify services without a reachable HTTP chain, including when a more specific TCP chain takes all matching names and addresses."
  && lib.assertMsg (!(refused apiMatch domainMatch)) "An HTTP chain serving additional names and addresses remains a valid Coraza attachment."
  && lib.assertMsg (!(lib.elem "coraza" service.idr.mesh.units)) "A gateway without opted-in applications needs no processor."
  && lib.assertMsg (lib.any (lib.hasInfix "meshClusters peer") (failed undeclaredUpstream)) "A mesh EDS cluster needs a declared peer."
  && lib.assertMsg (map (route: route.match.prefix) (lib.head hosts).routes == ["/a" "/b"]) "Routes that share a name must both stay."
  && lib.assertMsg (shadowedIngress false) "An opted-out application's winning route must not inherit the policy of a lower-priority application."
  && lib.assertMsg (shadowedIngress true) "A gateway role's winning route must not inherit the policy of an identical lower-priority application route."
  && lib.assertMsg (import ./coraza-routes.nix {inherit lib meshMachine owner manager failed;}) "Coraza route overrides must resolve uniquely within the application's own ingress routes or its reachable egress tables."
  && lib.assertMsg (lib.length replicaPolicies == 1 && (lib.head replicaPolicies).beforeCRS == replicaPolicy.beforeCRS && (lib.head replicaPolicies).afterCRS == replicaPolicy.afterCRS && !(lib.any (mentionsCoraza "") (failed agreeing))) "A gateway must accept the same effective policy from both replicas without doubling its SecLang directives."
  && lib.assertMsg (let
    policy = lib.head replicaPolicies;
  in
    policy.failureMode
    == null
    && policy.requestBodyLimitAction == null
    && policy.responseBodyLimitAction == null
    && agreeing.idr.coraza.policies ? ${top.idr-lib.hashJSON policy})
  "A Coraza revision must retain implicit mode defaults as null in the hashed policy."
  && lib.assertMsg (!(builtins.tryEval (builtins.deepSeq (replicaGateway (replicaPolicy // {mode = "block";})).idr.coraza.policies true)).success) "Replicas with different Coraza policies for one gateway must report a configuration conflict."
  && lib.assertMsg (smallBuffer {} && !(smallBuffer {request_body_buffer_limit = 65536;})) "A policy's own body limit must fit the buffer of each listener that serves its route, which the route can raise."
  && lib.assertMsg (formatter.secret_configs.token ? sds_config) "A %SECRET()% formatter's secret must load from its file."
  && lib.assertMsg (lib.hasPrefix builtins.storeDir bundle.validation_context.trusted_ca.filename) "A file that Nix writes must stay a path."
  && lib.assertMsg (lib.any (lib.hasInfix "listener http: absent") (failed missing)) "A matcher that leads to a missing filter chain must fail evaluation."
  && lib.assertMsg (domainsOf (branch "http" normalised.a).matcher == ["a.test" "b.test" "c.test" "d.test" "e.test" "s.test"] && (branch "http" normalised.a).matcher.on_no_match.action.name == "nullmatch") "The filter chains that an application defines without sources, whatever their names, must match its connections."
  && lib.assertMsg (domainsOf (branch "http" normalised.b).matcher == ["m.test" "s.test"] && domainsOf (branch "http" normalised.wider).matcher == ["egress.test" "m.test" "p.test"] && (branch "http" normalised.wider).matcher.on_no_match.action.name == "own") "A chain that several applications define must match the connections of each, besides the sources that one of them names."
  && lib.assertMsg (lib.all (chain: !(chain ? filter_chain_match)) sourcedListeners.http.filter_chains && !(sourcedListeners.http.filter_chain_matcher ? on_no_match)) "A chain's match must go into the matcher, which takes no connection from other sources."
  && lib.assertMsg (domainsOf (branch "edge" normalised.a).matcher == ["any"] && (lib.head (branch "edge" normalised.a).matcher.on_no_match.matcher.matcher_list.matchers).predicate ? not_matcher) "Enum values as numbers, and a literal ANY server name, must match as Envoy reads them."
  && lib.assertMsg (domainsOf (branch "https" normalised.a).matcher == ["*.test" "a.test"] && (branch "https" normalised.a).matcher.on_no_match.matcher.matcher_tree.exact_match_map.map.tls.action.name == "b") "An application's chains must be picked by its server names, then by what they name next."
  && lib.assertMsg (lib.sort (a: b: a < b) (map (matcher: matcher.on_match.action.name) (branch "protocols" normalised.a).matcher.matcher_list.matchers) == ["h1" "h2"]) "Application protocols must pick their chains."
  && lib.assertMsg (lib.all (text: lib.hasInfix text sharingFailures) [
    "listener http: filter chain nobody matches no source"
    "listener protocols: its default_filter_chain takes connections whatever their source"
    "listener same: filter chains x, y match the same connections"
    "listener suffix: filter chain s matches on address_suffix or suffix_len"
    "listener anonymous: a filter chain has no name"
    "listener chainless: it has no filter chains"
    "listener discovered: it has no filter chains"
    "listener matched: idr builds its filter_chain_matcher"
    "listener http: filter chain nullrange matches no source"
    "listener http: filter chain nullrange has a value of direct_source_prefix_ranges that Envoy does not take"
    "listener http: filter chain camelrange has a value of direct_source_prefix_ranges that Envoy does not take"
    "listener edge: filter chains dup1, dup2 match the same connections"
    "listener edge: filter chain camel matches on sourcePorts, which the matcher does not know"
    "prefixLen"
  ]) "Egress listeners whose chains a matcher by source cannot pick must fail evaluation."
  && lib.assertMsg (!(lib.any (listener: lib.hasInfix "listener ${listener}:" sharingFailures) ["https" "nulled"]) && !(lib.any (chain: lib.hasInfix "filter chain ${chain} matches no source" sharingFailures) ["plain" "333333333333-api" "empty" "null" "object" "nullmatch" "own" "shared" "pieces" "mixed" "egress" "external" "any"])) "The chains that applications define, or that name sources, must not fail evaluation for their sources."
  && lib.assertMsg (lib.any (lib.hasInfix "imports the idr.envoy.gateways.public.module of service 333333333333") (failed wrongIngress)) "An ingress must import only the modules of the services that chose it."
  && lib.assertMsg (bypass true && bypass false) "A forward proxy client must refuse uplink routes from joined services and namespace declarations."
  && lib.assertMsg (lib.any (lib.hasInfix "Choose one of idr.envoy.gateways.outbound.egress.forwardProxy") (failed (forwardGateway [conflictingModes]))) "A gateway built on its own must refuse conflicting proxy modes."
  && lib.assertMsg (map (cluster: cluster.name) (forwardGateway [grant forwardReplica]).idr.envoy.resources.clusters == map (suffix: "idr-forward-proxy-333333333333${suffix}") ["" "-tls" "-https" "-https1"]) "Equivalent grants for replicas must merge into one proxy policy and use TLS inspection by default."
  && lib.assertMsg (!(builtins.tryEval (builtins.deepSeq (forwardGateway [grant differentGrant]).idr.forwardProxy.clients true)).success) "Replicas of one mesh identity must agree on their proxy grant."
  && lib.assertMsg (lib.mapAttrs (_: proxy: proxy.url) namedProxies
    == {
      webhooks = "http://${proxyPeer.id}.mesh:3128";
      partner = "http://${proxyPeer.id}.mesh:${toString partnerGrant.port}";
    }) "Each proxy grant must expose its own URL and port."
  && lib.assertMsg (failed multiWorker == [] && failed multiGateway == []) "A worker and its replicas must be able to use several listeners on one proxy gateway."
  && lib.assertMsg (multiWorker.idr.envoy.gateways.outbound.egress.forwardProxy.url == null && multiWorker.idr.mesh.peers.${proxyPeer.id}.trust == []) "An unused single grant and grants with TLS disabled must leave CA trust unset."
  && lib.assertMsg (lib.attrNames multiWorker.idr.mesh.peers
    == [proxyPeer.id]
    && multiWorker.idr.mesh.peers.${proxyPeer.id}.psk.source.exec == proxyPeer.psk.exec
    && multiGateway.idr.mesh.peers.${workerId}.psk.source.exec == proxyPeer.psk.exec
    && lib.sort lib.lessThan (lib.unique (map (entry: entry.port) multiGateway.idr.mesh.peers.${workerId}.activeInbound)) == [3128 partnerGrant.port]) "One mesh peer PSK must grant both named listener ports."
  && lib.assertMsg (lib.attrNames proxyPolicies
    == ["3128" (toString partnerGrant.port)]
    && proxyPolicies."3128".allowPublic
    && !proxyPolicies."3128".allowHttp
    && proxyPolicies."3128".hostnames == []
    && !proxyPolicies.${toString partnerGrant.port}.allowPublic
    && proxyPolicies.${toString partnerGrant.port}.allowHttp
    && proxyPolicies.${toString partnerGrant.port}.hostnames == ["api.partner.example.test"]) "Each listener must use its own destination policy."
  && lib.assertMsg (!(builtins.tryEval (builtins.deepSeq conflictingProxyReplica.idr.forwardProxy.clients true)).success) "Replicas must agree on all of their named proxy grants."
  && lib.assertMsg (lib.attrNames proxyListeners
    == [publicListenerName partnerListenerName]
    && proxyListeners.${publicListenerName}.address.socket_address.port_value == 3128
    && partnerListener.address.socket_address.port_value == partnerGrant.port
    && lib.attrNames proxyClusters == [publicClusterName partnerClusterName]
    && partnerManager.stream_idle_timeout == "30s"
    && partnerManager.http_protocol_options
    == {
      allow_absolute_url = true;
      enable_trailers = true;
    }
    && proxyClusters.${partnerClusterName}.cluster_type.typed_config.dns_cache_config.dns_refresh_rate == "30s"
    && proxyClusters.${partnerClusterName}.per_connection_buffer_limit_bytes == 8192
    && proxyClusters.${partnerClusterName}.connect_timeout == "3s"
    && proxyClusters.${publicClusterName}.connect_timeout == "5s") "A grant's Envoy settings must apply to its listener and upstream cluster."
  && lib.assertMsg (failed combinedGateway
    == []
    && combinedListeners.published.filter_chains == publishedListener.filter_chains
    && !(combinedListeners.http ? filter_chain_matcher)
    && combinedListeners.${staticEgress} ? filter_chain_matcher
    && combinedListeners.${partnerListenerName} ? filter_chain_matcher) "A shared Envoy must keep native published ingress and source-scope only its mesh egress listeners."
  && lib.assertMsg (lib.attrNames combinedGateway.idr.network.links.physical.publish == ["ingress"]) "Enabling the HTTP redirect listener must not publish its port."
  && lib.assertMsg (lib.any (lib.hasInfix "egress listeners must be mesh-only") (failed publishedProxies)
    && lib.any (lib.hasInfix "listener ports must stay off idr.network.links.physical.publish") (failed publishedProxies)) "Both static and forward proxy listeners must refuse publication through the mesh."
  && lib.assertMsg (lib.any (lib.hasInfix "imports the idr.envoy.gateways.outbound.module") (failed wrongProxyGateway)
    && wrongProxyGateway.idr.forwardProxy.clients == {}) "A gateway must only import grants addressed to it."
  && lib.assertMsg (lib.any (lib.hasInfix "must set idr.forwardProxy.port to 3128") (failed wrongProxyPort)) "The legacy grant's listener port must match the gateway's port."
  && lib.assertMsg (lib.all (worker: lib.any (lib.hasInfix "must use a different listener port") (failed worker)) [duplicateProxy legacyProxyConflict]) "Every named or legacy proxy grant must use a different port for the same workload."
  && lib.assertMsg (refusedProxyField "httpConnectionManager" "route_config" {}
    && refusedProxyField "httpConnectionManager" "http_filters" []
    && refusedProxyField "cluster" "typed_extension_protocol_options" {}
    && refusedProxyField "cluster" "connectTimeout" "3s") "Named grants must keep Envoy's routes, HTTP filters and upstream TLS under IDR's control, and take Envoy's fields in snake_case."
  && lib.assertMsg (connectAuthorities customPortGateway
    == [''(?i:[a-z0-9][a-z0-9.-]*|\[[0-9a-f:.]+\]):(443|8443|9443)'']
    && internetPorts customPortGateway == [443 8443 9443]) "A grant's ports must extend its CONNECT tunnels and the gateway's internet access."
  && lib.assertMsg (connectAuthorities allPortsGateway
    == [''(?i:[a-z0-9][a-z0-9.-]*|\[[0-9a-f:.]+\]):[0-9]{1,5}'']
    && lib.any (port:
      port
      == {
        from = 1;
        to = 65535;
      }) (internetPorts allPortsGateway)) "allPorts must lift the destination port limit in Envoy and on the mesh link."
  && lib.assertMsg (lib.sort lib.lessThan (connectAuthorities namedPortGateway)
    == ["api.example.test:443" "api.example.test:8443"]
    && lib.sort lib.lessThan (httpAuthorities namedPortGateway)
    == ["api.example.test" "api.example.test:80" "api.example.test:8443"]) "Hostname grants must allow their listed ports exactly, beside 443 and 80."
  && lib.assertMsg (connectAuthorities hostnameAllPortsGateway
    == [''(?i:api\.example\.test):[0-9]{1,5}'']
    && httpAuthorities hostnameAllPortsGateway
    == [''(?i:api\.example\.test)(?::[0-9]{1,5})?'']) "Hostname grants with allPorts must match their name on any port."
  && lib.assertMsg (lib.any (message: lib.hasInfix "destination port" message && lib.hasInfix "ports" message) (failed (forwardGateway [duplicateDestinationPorts]))) "A grant must refuse duplicate destination ports."
  && lib.assertMsg (map (lib.hasInfix "DNS upstream for auth.example.test. ") (unresolvedHosts {}) == [true]) "An egress must refuse a host name that it cannot resolve."
  && lib.assertMsg (lib.all (gateway: unresolvedHosts gateway == []) [
    {idr.network.dns.zones."example.test".nameservers = ["192.0.2.53"];}
    {idr.mesh.peers."444444444444".names = ["*.example.test"];}
    {idr.network.placement = "root";}
  ]) "An egress must accept hosts that a DNS zone or a mesh peer's names resolve."
  && lib.assertMsg (failed blockedGateway
    == []
    && lib.any (range:
      range.address_prefix
      == "203.0.113.10"
      && range.prefix_len == 32)
    (lib.head blockedGateway.idr.envoy.resources.clusters).cluster_type.typed_config.dns_cache_config.resolved_address_filter.ranges
    && lib.any (range:
      range.address_prefix
      == "2001:db8:42::"
      && range.prefix_len == 48)
    (lib.head blockedGateway.idr.envoy.resources.clusters).cluster_type.typed_config.dns_cache_config.resolved_address_filter.ranges) "Blocked destinations must join the DNS cache's address filter."
  && lib.assertMsg (lib.all (destination: !(builtins.tryEval (builtins.deepSeq (invalidBlocked destination).idr.envoy.resources.clusters true)).success) ["10.0.0.999" "1234" "2001::db8::1" ":::" "1:2:3:4:5:6:7:8:9"]) "A blocked destination must be a real IP address."
  && lib.assertMsg (failed tlsGateway == [] && tlsWorker.idr.mesh.peers.${proxyPeer.id}.trust == ["ca"]) "Forward proxy grants must use TLS inspection and trust the egress CA by default."
  && lib.assertMsg (lib.any (lib.hasInfix "need idr.envoy.caSecret") (failed tlsWithoutCa)) "Decrypting grants must need the gateway's CA."
  && lib.assertMsg (lib.any (lib.hasInfix "tlsPassthrough needs") (failed (forwardGateway [passthroughWithoutTls]))) "tlsPassthrough must need tls."
  && lib.assertMsg (tlsGateway.idr.envoy.issued == ["api.example.test" "certificate-signer"] && tlsGateway.idr.envoy.signer.issue && (tlsFile "signer.json").maxNames == 1024 && (tlsFile "signer.json").clients == [tlsWorker.idr.mesh.id]) "Hostname grants must have their names issued, and grants for any name the signer."
  && lib.assertMsg (lib.allUnique (map (entry: entry.label) tlsIssued)
    && lib.allUnique (map (entry: entry.combined) tlsIssued)
    && (lib.last tlsIssued).days == 3) "The signer's intermediate must have its own issuance files and room for a missed daily renewal."
  && lib.assertMsg (lib.all (name: lib.elem name tlsClusters) ["${inspectedName}-tls" "${inspectedName}-https" "${inspectedName}-https1" "${decryptedName}-tls"]
    && (outerRoute inspectedName "idr-forward-proxy").route.cluster
    == "${inspectedName}-tls"
    && (lib.head (outerRoute inspectedName "idr-forward-proxy").route.upgrade_configs).connect_config.proxy_protocol_config.version == "V2") "A decrypting grant's tunnels must go to its internal listener with the client's address."
  && lib.assertMsg (tlsListeners."${inspectedName}-tls".internal_listener
    == {}
    && !(tlsListeners."${inspectedName}-tls".filter_chain_matcher ? on_no_match)
    && map (secret: secret.name) (tlsChain inspectedName).transport_socket.typed_config.common_tls_context.tls_certificate_sds_secret_configs == ["tls:api.example.test" "tls:certificate-signer"]) "A strict hostname grant must decrypt matching tunnels with its issued certificates and refuse other tunnels."
  && lib.assertMsg (tlsListeners."${decryptedName}-tls".filter_chain_matcher
    ? on_no_match
    && (tlsChain decryptedName).transport_socket.typed_config.common_tls_context.custom_tls_certificate_selector.name == "envoy.tls.certificate_selectors.on_demand_secret"
    && (tlsChain decryptedName).transport_socket.typed_config.disable_stateless_session_resumption) "A grant for any name must ask the signer, and pass through what it does not decrypt."
  && lib.assertMsg (lib.head (tlsFilters inspectedName) == "idr.coraza.egress" && lib.head (tlsFilters decryptedName) == "idr.coraza.egress") "Coraza must inspect each decrypted request of its client."
  && lib.assertMsg (!(lib.elem "idr.coraza.egress" (connectFilters (outerManager inspectedName "idr-forward-proxy")))
    && lib.elem "idr.coraza.egress" (connectFilters (lib.head (lib.head combinedListeners.${staticEgress}.filter_chains).filters).typed_config)) "Only forward proxy CONNECT requests skip egress Coraza."
  && lib.assertMsg (lib.any (cluster: cluster.name == "idr-certificates") (tlsFile "envoy.json").static_resources.clusters
    && lib.any (extension: extension.name == "envoy.bootstrap.internal_listener") (tlsFile "envoy.json").bootstrap_extensions) "A forward proxy must have the signer's cluster and internal listeners from its start."
  && lib.assertMsg ((file "envoy.json").node.metadata.domain_matchers == [1 2 1] && lib.length (file "envoy.json").node.metadata.virtual_hosts == 2) "Lists named like Envoy's own fields must merge only where Envoy has them."
  && lib.assertMsg (tcpAdmin.file == null && tcpAdmin.tcp.port == 9901 && tcpAdmin.tcp.path == "/stats/prometheus") "Scrape a TCP admin listener directly."
  && lib.assertMsg ((file "envoy.json").admin.address.pipe.path == "/run/idr-envoy-proxy/admin") "Setting an admin field must keep the admin socket."
  && lib.assertMsg (lib.length (file "envoy.json").node.metadata.resources.clusters == 2 && !((file "envoy.json").node.metadata.credential ? sds_config)) "Metadata must stay as written."
  && lib.assertMsg (map (chain: chain.name or null) (lib.head (file "xds/listeners/lds.json").resources).filter_chains == ["http" null]) "Named filter chains must merge beside unnamed ones."
  && lib.assertMsg (localInput.idr.envoy.gateways.outbound.egress.secrets.header.secrets.TOKEN.secrets.RAW == top.idr-lib.secretSourceOf localInput.idr.secrets.token) "A gateway must get a secret's source instead of its path on the machine, also in nested generators."
  && lib.assertMsg (lib.any (lib.hasInfix "allow_paths") (failed exactStats) && !(lib.any (lib.hasInfix "allow_paths") (failed service))) "Admin paths must allow the statistics query that deployments read."
  && lib.assertMsg (lib.any (cluster: removeAttrs cluster ["@type"] == {name = "ordered";}) (file "xds/clusters/cds.json").resources) "An element placed by mkBefore must merge as its content."
  && lib.assertMsg (map (cluster: removeAttrs cluster ["@type"]) (lib.filter (cluster: cluster.name == "backend") (file "xds/clusters/cds.json").resources)
    == [
      {
        name = "backend";
        type = "STATIC";
        connect_timeout = "1s";
      }
    ]) "Elements must merge by a name given with a priority."
  && lib.assertMsg (lib.any (cluster: removeAttrs cluster ["@type"] == {name = "wrapped";}) (file "xds/clusters/cds.json").resources) "An element with a priority and an order must merge as its content."
  && lib.assertMsg (lib.length (file "envoy.json").node.metadata.route_config.virtual_hosts == 2 && (file "envoy.json").node.metadata.custom_match.typed_config.domain_matchers == [1 1 3]) "Lists in metadata must keep their elements wherever they are."
  && lib.assertMsg (!(lib.hasInfix "/run/elsewhere" (builtins.toJSON (file "secrets.json")))) "Metadata shaped like a secret reference must not stage a secret."
  && lib.assertMsg (map (chain: chain.name or null) (lib.findFirst (listener: listener.name == "keys") null (file "xds/listeners/lds.json").resources).filter_chains == [null "#0" "" ""]) "Unnamed filter chains must stay apart from named ones and from each other."
  && lib.assertMsg (lib.any (lib.hasInfix "same name in Envoy's statistics") (failed sameStatistics)) "Names that Envoy's statistics spell the same must fail evaluation."
  && lib.assertMsg (!(lib.any (lib.hasInfix "allow_paths") (failed allPaths))) "An empty allow_paths must pass."
  && lib.assertMsg (!(lib.any (lib.hasInfix "snake_case") (failed service))) "Fields spelled the same in both cases, as credential, must pass."
  && lib.assertMsg (lib.any (message: lib.hasInfix "idr.envoy.admin.address.socketAddress" message && lib.hasInfix "idr.envoy.resources.listeners[0].filterChains" message && !(lib.hasInfix "metadata" message) && !(lib.hasInfix "routeConfig" message)) (failed camelCase)) "Fields that idr reads must be refused in lowerCamelCase, outside free-form fields."
  && lib.assertMsg (lib.any (lib.hasInfix "not in static_resources.listeners") (failed staticListener)) "A static listener must fail evaluation."
  && lib.assertMsg (lib.sort lib.lessThan mentioned.shared.recipientMachines == ["first" "second"]) "Mentions of one certificate must add up their recipients."
  && lib.assertMsg (!(builtins.tryEval (builtins.deepSeq conflicting true)).success) "One certificate with different files must fail evaluation."
  && lib.assertMsg (lib.any (lib.hasInfix "route table guarded: envoy.filters.http.ext_authz") (unguardedFailures [] [] enabling)) "A route that turns on a filter its connection manager lacks must fail evaluation."
  && lib.assertMsg (unguardedFailures [authz] [] enabling == [] && unguardedFailures [] [] disabling == [] && unguardedFailures [authz] [{upgrade_type = "websocket";}] enabling == []) "Routes whose filters run, or that turn off a missing filter, must pass."
  && lib.assertMsg (unguardedFailures [] [] (wrapped true) == [] && unguardedFailures [] [] (wrapped false) != []) "Only an explicitly optional filter wrapper may refer to a missing filter."
  && lib.assertMsg (lib.all (perFilter:
    lib.any (lib.hasInfix "envoy.filters.http.ext_authz (in upgrades)")
    (unguardedFailures [authz] [upgradeWithoutAuthz] perFilter)) [enabling (wrapped true)]) "An upgrade must include any installed filter that a route turns on, including one with optional configuration."
  && lib.assertMsg (timedUnit.environment.IDR_ENVOY_APPLY_TIMEOUT
    == "45"
    && timedUnit.environment.IDR_ENVOY_STARTUP_TIMEOUT == "110"
    && timedUnit.serviceConfig.TimeoutStartSec == 90 + 4 * 30 + 60
    && service.idr.envoy.applyTimeoutSeconds == 15
    && service.idr.envoy.startupTimeoutSeconds == 50) "The waits of a start and a reload must reach the supervisor and systemd's own limit."
  && lib.assertMsg (sopsReload
    == [
      (builtins.toJSON {
        file = (lib.importJSON ../../testing/fixtures/runtime-secrets/initial.enc.json).api_token;
        key = "api_token";
        format = "json";
      })
    ]) "A deployment must reload Envoy itself when a SOPS secret it uses changes, also its key."
