# How idr.envoy becomes Envoy's files, and which mistakes evaluation refuses.
# Evaluated only.
{
  top,
  lib,
  system,
}: let
  typed = type: {"@type" = "type.googleapis.com/envoy.extensions.${type}";};
  pkgs = top.inputs.nixpkgs.legacyPackages.${system};
  machine = services:
    (top.inputs.nixpkgs.lib.nixosSystem {
      inherit system;
      specialArgs = {inherit (top) inputs;};
      modules = [
        {
          imports = builtins.attrValues {inherit (top.self.modules.nixos) mesh sops secrets systemd;};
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
  # A SOPS secret that Envoy uses, whose changes a deployment reloads Envoy
  # for and waits for.
  sopsReload =
    (machine {
      proxy = {config, ...}: {
        imports = [(envoy {})];
        idr.secrets-source.token = {
          sopsFile = ../../devshell/checks/fixtures/runtime-secrets/initial.enc.json;
          format = "json";
          key = "api_token";
        };
        idr.envoy.resources.secrets = [
          {
            name = "token";
            generic_secret.secret = config.idr.secrets.token;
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
        idr.envoy.admin.allow_paths = [{exact = "/server_info";} {exact = "/stats";} {exact = "/config_dump";}];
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
        idr.secrets-source.token.exec = "printf %s public-test-token";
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
  meshMachine = services:
    (top.inputs.nixpkgs.lib.nixosSystem {
      inherit system;
      specialArgs = {inherit (top) inputs;};
      modules = [
        {
          imports = builtins.attrValues {inherit (top.self.modules.nixos) mesh sops secrets systemd;};
          idr.mesh.etcd.main = {
            ipv6Prefix = "fdb4:cb46:0ef1";
            endpoint = "http://localhost:2379";
          };
          system.services = services;
        }
      ];
    })
    .config;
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
  import ./gateways.nix {inherit lib top meshMachine failed;}
  && lib.assertMsg ((file "envoy.json").node.metadata.weights == [1 2 1]) "Opaque lists must keep their order and repeated elements."
  && lib.assertMsg (map (route: route.match.prefix) (lib.head hosts).routes == ["/a" "/b"]) "Routes that share a name must both stay."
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
  && lib.assertMsg ((file "envoy.json").node.metadata.domain_matchers == [1 2 1] && lib.length (file "envoy.json").node.metadata.virtual_hosts == 2) "Lists named like Envoy's own fields must merge only where Envoy has them."
  && lib.assertMsg ((file "envoy.json").admin.address.pipe.path == "/run/idr-envoy-proxy/admin") "Setting an admin field must keep the admin socket."
  && lib.assertMsg (lib.length (file "envoy.json").node.metadata.resources.clusters == 2 && !((file "envoy.json").node.metadata.credential ? sds_config)) "Metadata must stay as written."
  && lib.assertMsg (map (chain: chain.name or null) (lib.head (file "xds/listeners/lds.json").resources).filter_chains == ["http" null]) "Named filter chains must merge beside unnamed ones."
  && lib.assertMsg (!(builtins.tryEval (builtins.deepSeq localInput.idr.envoy.gateways.outbound.egress.secrets.header true)).success) "A gateway secret must reject machine-local references even in nested generators."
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
  && lib.assertMsg (sopsReload
    == [
      (builtins.toJSON {
        file = builtins.hashFile "sha256" ../../devshell/checks/fixtures/runtime-secrets/initial.enc.json;
        key = "api_token";
        format = "json";
      })
    ]) "A deployment must reload Envoy itself when a SOPS secret it uses changes, also its key."
