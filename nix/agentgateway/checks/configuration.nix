# How idr.agentgateway-server becomes agentgateway's files, and which
# mistakes evaluation refuses. Evaluated only.
{
  top,
  lib,
  system,
}: let
  machine = services:
    (top.inputs.nixpkgs.lib.nixosSystem {
      inherit system;
      specialArgs = {inherit (top) inputs;};
      modules = [
        {
          imports = builtins.attrValues {inherit (top.self.modules.nixos) mesh sops secrets systemd;};
          system.services = services;
          # A mesh, which a service and its gateway must share.
          idr.mesh = {
            enable = true;
            etcd.main = {
              ipv6Prefix = "fd00:1234:5678";
              endpoint = "http://main.etcd.internal:1023";
              username = "mesh";
              password.exec = "printf password";
            };
          };
        }
      ];
    })
    .config;
  gateway = configurations: {
    imports = [top.self.modules.service.agentgateway-server] ++ configurations;
    idr.mesh.id = "222222222222";
  };
  # A runtime secret reference, as idr.secrets gives.
  secret = name: {
    path = "/run/test-secrets/${name}";
    group = "root";
    reloadTarget = "test-${name}-reload.target";
    restartTarget = "test-${name}-restart.target";
  };
  pathSecret = name: secret name // {path = /run/test-secrets/${name};};
  evaluated = configurations: (machine {gateway = gateway configurations;}).system.services.gateway;
  file = service: name: builtins.unsafeDiscardStringContext service.configData.${name}.source.text;
  failed = service: map (assertion: assertion.message) (lib.filter (assertion: !assertion.assertion) service.assertions);

  # An application's model and backend, and what a role adds to each.
  application.idr.agentgateway-server = {
    gateways.llm.port = 80;
    llm = {
      gateways = ["llm"];
      models = [
        {
          id = "chat";
          name = "gpt-test";
          provider = "openAI";
        }
        {
          name = "gpt-test";
          provider = "anthropic";
        }
      ];
    };
    backends = [
      {
        name = "api";
        host = "api.example.test:443";
      }
    ];
    policies = [
      {
        name = {
          namespace = "default";
          name = "headers";
        };
        policy.requestHeaderModifier.set.fromApplication = "application";
      }
    ];
    routes = [
      {
        matches = [{path.regex = "^/v1/.*$";}];
        backends = [{backend = "api";}];
      }
    ];
  };
  role.idr.agentgateway-server = {
    llm.models = [
      {
        id = "chat";
        params.apiKey.file = secret "provider";
      }
      {
        name = "gpt-test";
        provider = "gemini";
      }
    ];
    backends = [
      {
        name = "api";
        policies.backendTLS.root = secret "ca";
        # Where agentgateway takes a text or a file, the text.
        policies.backendAuth.key = secret "upstream";
      }
      {
        name = "other";
        host = "other.example.test:443";
        # A key that is no TLS setting's is a text.
        policies.backendAuth.aws.secretAccessKey = secret "upstream";
      }
    ];
    policies = [
      {
        name = {
          namespace = "default";
          name = "headers";
        };
        policy.requestHeaderModifier.set.fromRole = "role";
      }
      {
        name = {
          namespace = "other";
          name = "headers";
        };
        policy.requestHeaderModifier.set.fromOtherNamespace = "other";
      }
    ];
    config.session.key = secret "session";
    config.statsAddr = "[::]:9000";
  };
  service = evaluated [application role];
  config = builtins.fromJSON (file service "config.json");
  settings = builtins.fromJSON (file service "settings.json");
  credential = name: "secret-${builtins.substring 0 16 (builtins.hashString "sha256" "/run/test-secrets/${name}")}";
  named = name: lib.findFirst (secret: secret.name == credential name) null settings.secrets;

  only = configuration: failed (evaluated [configuration]);
  corazaGateway = server: evaluated [{idr.agentgateway-server = server;}];
  protected = {
    gateways.default.port = 8080;
    routes = [
      {
        name = "api";
        backends = [{host = "origin.mesh:80";}];
      }
      {
        name = "plain";
        backends = [{host = "plain.mesh:80";}];
      }
    ];
    coraza.routes.api = {
      mode = "block";
      crs = false;
    };
  };
  protectedConfig = builtins.fromJSON (file (corazaGateway protected) "config.json");
  defaultCaller = default: {
    inherit default;
    routes = {};
    endpoints = {};
  };
  callerService = id: settings: {
    imports = [top.self.modules.service.agentgateway];
    idr.mesh.id = id;
    idr.agentgateway =
      {
        id = "222222222222";
        psk.exec = "printf psk";
      }
      // settings;
  };
  # A native route may have the same name as an implicit feature. Both
  # clients use the normal generated gateway module to declare their choices.
  selectiveGateway = first: second: let
    clients =
      (machine {
        first = callerService "333333333333" first;
        second = callerService "444444444444" second;
        gateway = {
          imports = [clients.first.idr.agentgateway.module clients.second.idr.agentgateway.module];
          idr.mesh.id = "222222222222";
          idr.agentgateway-server = {
            gateways = {
              default.port = 8080;
              wire = {
                port = 9000;
                protocol = "TCP";
              };
            };
            routes = [
              {
                name = "base";
                backends = [{host = "base.mesh:80";}];
              }
              {
                name = "llm";
                backends = [{host = "application.mesh:80";}];
              }
              {
                name = "external";
                policies.extProc.host = "external.mesh:9000";
              }
              {
                name = "unattached";
                gateways = ["wire"];
                backends = [{host = "other.mesh:80";}];
              }
            ];
            llm.models = [];
          };
        };
      }).system.services;
  in
    clients.gateway;
  selected = selectiveGateway {
    coraza = {
      mode = "block";
      crs = false;
      requestBody = false;
    };
    corazaRoutes = {
      llm = {};
      external = null;
    };
    corazaEndpoints.llm = null;
  } {corazaRoutes.base = {responseBody = true;};};
  selectedNative = builtins.fromJSON (file selected "config.json");
  selectedRoute = name: lib.findFirst (r: r.name == name) null selectedNative.routes;
  # Every caller branch of a route points at its effective CIDR-to-policy
  # table. Neither of these routes has a static policy or fallback branch.
  callerPolicies = name: let
    entries = (selectedRoute name).policies.extProc.conditional;
    groups = lib.unique (map (e: builtins.fromJSON e.metadataContext."agentgateway.dev.grpc_initial_metadata".idr-coraza-callers) entries);
  in
    assert lib.length groups == 1 && lib.all (e: e ? condition) entries;
      lib.mapAttrs (_: id: selected.idr.coraza.policies.${id}) selected.idr.coraza.callerGroups.${lib.head groups};
  defaultSelection = callerPolicies "base";
  replacement = callerPolicies "llm";
  firstRange = "fd00:1234:5678:3333:3333:3333::/96";
  secondRange = "fd00:1234:5678:4444:4444:4444::/96";
  allOff = selectiveGateway {
    corazaRoutes.llm = null;
    corazaEndpoints.llm = null;
  } {};
  # Two instances with the same mesh identity contribute to one gateway.
  # The gateway must see an explicit declaration from the opted-out replica.
  replicas = first: second: let
    replicaModule = settings: (machine {client = callerService "333333333333" settings;}).system.services.client.idr.agentgateway.module;
  in
    (evaluated [(replicaModule first) (replicaModule second)]).idr.agentgateway-server.coraza.callers.${firstRange};
  replicaOptIn = {corazaRoutes.api = {mode = "block";};};
  invalidSelectors = failed (selectiveGateway {
    corazaRoutes = {
      missing = null;
      unattached = {};
    };
    corazaEndpoints.mcp = null;
  } {});
  invalidEndpointKey =
    failed
    (machine {
      client = callerService "333333333333" {corazaEndpoints.tools = {};};
    }).system.services.client;
  # Two callers use the same header-only request policy on a route. One
  # blocks on its request body, the other inspects its body in detect mode.
  # The fallback retains the route's header-only request processing.
  trailerModes = let
    service = evaluated [
      ({config, ...}: let
        route = config.idr.agentgateway-server.coraza.routes.api;
      in {
        idr.agentgateway-server = lib.recursiveUpdate protected {
          coraza.routes.api = {
            requestBody = false;
            responseBody = true;
          };
          coraza.callers = {
            "fd00:1234:5678:3333:3333:3333::/96" = defaultCaller (route // {requestBody = true;});
            "fd00:1234:5678:4444:4444:4444::/96" = defaultCaller (
              route
              // {
                requestBody = true;
                mode = "detect";
              }
            );
          };
        };
      })
    ];
    routes = (builtins.fromJSON (file service "config.json")).routes;
    entries = (lib.head routes).policies.extProc.conditional;
  in
    lib.listToAttrs (map (entry: let
      inherit (entry.processingOptions) requestBodyMode requestTrailerMode responseTrailerMode;
    in
      lib.nameValuePair requestBodyMode [requestTrailerMode responseTrailerMode])
    entries);
  refusedCoraza = text: changes:
    lib.any (lib.hasInfix text) (failed (corazaGateway (protected // changes)));
  nativeProcessor = name: {
    target.route = {
      inherit name;
      namespace = "default";
    };
    policy.extProc.host = "external.mesh:9000";
  };

  # All the native targets in one standalone gateway, including LLM/MCP's
  # generated routes. A diagnostic names exactly the policies competing
  # with the caller's extProc.
  nativeTargets = let
    listener = {
      gatewayName = "default";
      gatewayNamespace = "default";
    };
    route = namespace: name: {inherit namespace name;};
    api = route "apps" "api";
  in {
    all-listeners.gateway = listener;
    anonymous.route = route "default" "route1";
    application.route = api;
    kind.route = api // {kind = "HTTPRoute";};
    listener.gateway = listener // {listenerName = "default";};
    llm.route = route "internal" "llm:request";
    mcp.route = route "internal" "default";
    port.gateway = listener // {port = 8080;};
    rule.route = api // {ruleName = "primary";};
    wrong-llm-namespace.route = route "default" "llm:request";
    wrong-mcp-namespace.route = route "default" "default";
    wrong-namespace.route = api // {namespace = "default";};
  };
  targetErrors = failed (evaluated [
    ({config, ...}: {
      idr.agentgateway-server = {
        inherit (protected) gateways;
        routes = [
          {
            name = "api";
            namespace = "apps";
            ruleName = "primary";
            matches = [{path.pathPrefix = "/api";}];
            backends = [{host = "origin.mesh:80";}];
          }
          {
            matches = [{path.pathPrefix = "/anonymous";}];
            backends = [{host = "other.mesh:80";}];
          }
        ];
        llm.models = [];
        mcp.targets = [];
        coraza.routes.api = {};
        coraza.callers."fd00:1234:5678:3333:3333:3333::/96" = defaultCaller config.idr.agentgateway-server.coraza.routes.api;
        policies =
          lib.mapAttrsToList (label: target: {
            name = {
              namespace = "test";
              name = label;
            };
            inherit target;
            policy.extProc.host = "external.mesh:9000";
          })
          nativeTargets;
      };
    })
  ]);
  overlappingTargets = lib.filter (name: lib.any (lib.hasInfix "policies.test/${name}.policy.extProc") targetErrors) (lib.attrNames nativeTargets);

  # An application that adds a model with its own key to the gateway, and the
  # gateway that imports its module.
  shared = machine {
    client = {
      imports = [top.self.modules.service.agentgateway];
      idr.mesh.id = "333333333333";
      idr.agentgateway = {
        id = "222222222222";
        psk.exec = "printf psk";
        names = ["api.example.test"];
        tls = ["api.example.test"];
        recipientMachines = ["another-project"];
        # A map with names of a source's fields is no source.
        gateways.template.port = 8081;
        routes = [
          {
            name = "headers";
            policies.requestHeaderModifier.set.template = "blue";
          }
        ];
        llm.models = [
          # Two of a name, which their `matches` would tell, each with its key.
          {
            name = "gpt-twin";
            provider = "openAI";
            params.apiKey.file = {
              exec = "printf first";
              secrets = {};
            };
          }
          {
            name = "gpt-twin";
            provider = "anthropic";
            params.apiKey.file = {
              exec = "printf second";
              secrets = {};
            };
          }
          {
            id = "client";
            name = "gpt-client";
            provider = "openAI";
            # Read from SOPS, with a recipient of another project.
            params.apiKey.file = {
              sopsFile = ./configuration.nix;
              key = "key";
            };
            # Generated, on the gateway's machine.
            backendTLS.root = {
              exec = "printf ca";
              secrets = {};
            };
          }
        ];
      };
    };
    gateway = hubRole;
  };
  # The gateway's role, which a second machine runs too.
  hubRole = {
    imports = [top.self.modules.service.agentgateway-server shared.system.services.client.idr.agentgateway.module];
    idr.mesh.id = "222222222222";
    idr.mesh.tls.caSecret = secret "gateway-ca";
    idr.agentgateway-server = {
      # LLM on one gateway, MCP on a listener of another, and the UI alone
      # on a third, which the application does not reach.
      gateways = {
        llm.port = 80;
        tools = {
          port = 8080;
          listeners = [{name = "mcp";} {name = "other";}];
        };
        ui.port = 8082;
      };
      # One gateway may be named alone.
      llm.gateways = "llm";
      mcp.gateways = ["tools/mcp"];
      ui.gateways = ["ui"];
      llm.models = [
        {
          id = "client";
          authorization.rules = ["true"];
        }
      ];
    };
  };
  # A second instance of the gateway, on a machine without the application.
  replica = (machine {gateway = hubRole;}).system.services.gateway;
  # The README's gateway on a public domain: an application of an ingress,
  # which opens the gateway's port to the ingress and checks API keys, and
  # the ingress, which forwards to it.
  public =
    (machine {
      gateway = {config, ...}: {
        imports = [top.self.modules.service.agentgateway-server top.self.modules.service.envoy-gateways];
        idr.mesh.id = "222222222222";
        idr.mesh.peers.${config.idr.envoy.gateways.public.id}.inbound.http = {
          proto = "tcp";
          port = 8082;
        };
        idr.agentgateway-server = {
          gateways.public = {
            port = 8082;
            apiKey = {
              mode = "strict";
              keys = [
                {
                  key = secret "partner";
                  allowedModels = ["gpt-5.5"];
                }
              ];
            };
          };
          llm.gateways = ["public"];
        };
        idr.envoy.gateways.public = let
          name = "${config.idr.mesh.id}-llm";
        in {
          id = "555555555555";
          psk.exec = "printf psk";
          ingress.envoy.resources = {
            routes = [
              {
                name = config.idr.envoy.gateways.public.ingress.routes;
                virtual_hosts = [
                  {
                    inherit name;
                    domains = ["llm.example.com"];
                    routes = [
                      {
                        match.prefix = "/";
                        route = {
                          cluster = name;
                          timeout = "0s";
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
                load_assignment = {
                  cluster_name = name;
                  endpoints = [
                    {
                      lb_endpoints = [
                        {
                          endpoint.address.socket_address = {
                            address = "${config.idr.mesh.id}.mesh";
                            port_value = 8082;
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
      };
      ingress = {
        imports = [top.self.modules.service.envoy public.gateway.idr.envoy.gateways.public.module];
        idr.mesh.id = "555555555555";
      };
    })
    .system
    .services;
  referring =
    (machine {
      client = {
        imports = [top.self.modules.service.agentgateway];
        idr.mesh.id = "333333333333";
        idr.agentgateway = {
          id = "222222222222";
          psk.exec = "printf psk";
          backends = [
            {
              name = "api";
              policies.backendAuth.key.value.file = {
                exec = "cat";
                secrets.inner = secret "inner";
              };
            }
          ];
        };
      };
      gateway = {
        imports = [referring.client.idr.agentgateway.module];
        idr.mesh.id = "222222222222";
      };
    })
    .system
    .services;
  hub = shared.system.services.gateway;
  hubConfig = builtins.fromJSON (file hub "config.json");
  hubSettings = builtins.fromJSON (file hub "settings.json");
  misplaced =
    (machine {
      client = {
        imports = [top.self.modules.service.agentgateway];
        idr.mesh.id = "333333333333";
        idr.agentgateway = {
          id = "444444444444";
          psk.exec = "printf psk";
        };
      };
      gateway = {
        imports = [misplaced.client.idr.agentgateway.module];
        idr.mesh.id = "222222222222";
      };
    })
    .system
    .services;
  # A reference that asks for a path where agentgateway takes text, and the
  # key of OIDC's cookies, which agentgateway takes from its environment.
  marking = evaluated [
    {
      idr.agentgateway-server = {
        mcp.targets = [
          {
            name = "tools";
            stdio = {
              cmd = "tools";
              args = [(secret "token")];
              env.TOKEN_FILE = secret "token" // {asPath = true;};
            };
          }
        ];
        oidcCookieSecret = secret "cookie";
      };
    }
  ];
  markingConfig = builtins.fromJSON (file marking "config.json");
  markingSecret = name: lib.findFirst (secret: secret.name == credential name) null (builtins.fromJSON (file marking "settings.json")).secrets;
  # An application's source that asks for a path, and a reference that so
  # asks, which an application cannot give either.
  markedApplication = reference: let
    services =
      (machine {
        client = {
          imports = [top.self.modules.service.agentgateway];
          idr.mesh.id = "333333333333";
          idr.agentgateway = {
            id = "222222222222";
            psk.exec = "printf psk";
            mcp.targets = [
              {
                name = "tools";
                stdio = {
                  cmd = "tools";
                  env.TOKEN_FILE =
                    if reference
                    then secret "own" // {asPath = true;}
                    else {
                      exec = "printf token";
                      secrets = {};
                      asPath = true;
                    };
                };
              }
            ];
          };
        };
        gateway = {
          imports = [services.client.idr.agentgateway.module];
          idr.mesh.id = "222222222222";
        };
      })
    .system
    .services;
  in
    services;
  # The ports that an application may reach on a gateway of this
  # configuration.
  opened = server: let
    services =
      (machine {
        client = {
          imports = [top.self.modules.service.agentgateway];
          idr.mesh.id = "333333333333";
          idr.agentgateway = {
            id = "222222222222";
            psk.exec = "printf psk";
          };
        };
        gateway = {
          imports = [services.client.idr.agentgateway.module];
          idr.mesh.id = "222222222222";
          idr.agentgateway-server = server;
        };
      })
      .system
      .services;
  in
    lib.sort lib.lessThan (map (allowed: allowed.port) services.gateway.idr.mesh.peers."333333333333".activeInbound);
in
  # A model merges by its id, and one without stays as it is.
  assert map (model: model.provider) config.llm.models == ["openAI" "anthropic" "gemini"];
  assert (lib.head config.llm.models).params.apiKey.file == "@IDR_SECRETS@/${credential "provider"}";
  # A backend merges by its name; idr adds the one that tells the generation.
  assert map (backend: backend.name) config.backends == ["api" "other" "idr-generation-@IDR_GENERATION@"];
  assert (lib.head config.backends).host == "api.example.test:443";
  assert (lib.head config.backends).policies.backendTLS.root == "@IDR_SECRETS@/${credential "ca"}";
  # A policy's name is a resource name object, whose namespace and name both
  # identify it.
  assert lib.length config.policies == 2;
  assert (lib.head config.policies).policy.requestHeaderModifier.set
  == {
    fromApplication = "application";
    fromRole = "role";
  };
  assert (lib.elemAt config.policies 1).policy.requestHeaderModifier.set
  == {
    fromOtherNamespace = "other";
  };
  # agentgateway expands variables: the configuration's `$` stands for itself.
  assert lib.hasInfix "^/v1/.*$$" (file service "config.json");
  assert (lib.head config.routes).matches == [{path.regex = "^/v1/.*$$";}];
  # Each process has its own sockets, and the supervisor serves the statistics.
  assert config.config.adminAddr == "unix:\${IDR_AGENTGATEWAY_PROCESS}/admin";
  assert config.config.statsAddr == "unix:\${IDR_AGENTGATEWAY_PROCESS}/stats";
  assert failed (evaluated [{idr.agentgateway-server.backends = null;}]) == [];
  assert settings.stats == "[::]:9000";
  # A collector reads the statistics where the supervisor serves them.
  assert lib.mapAttrs (_: metrics: {
    inherit (metrics) format;
    inherit (metrics.tcp) address port;
  })
  service.idr.telemetry.metrics
  == {
    agentgateway = {
      format = "prometheus";
      address = "::1";
      port = 9000;
    };
  };
  assert (evaluated [{idr.agentgateway-server.config.statsAddr = "127.0.0.2:9100";}]).idr.telemetry.metrics.agentgateway.tcp.address == "127.0.0.2";
  # The alert on the statistics names the service's source, and goes with them.
  assert lib.hasInfix ''{source="gateway"}'' service.idr.telemetry.alerts.idr-agentgateway.rules.IdrAgentgatewayConfigRefused.expr;
  assert let
    off = (evaluated [{idr.agentgateway-server.config.statsAddr = "off";}]).idr.telemetry;
  in
    off.metrics == {} && off.alerts == {};
  assert config.config.storage.mode == "readOnly";
  assert config.config.connectionTerminationDeadline == "30s";
  # A secret is a file where agentgateway reads one, and text in the
  # configuration everywhere else, as the session key.
  assert config.config.session.key == "@IDR_INLINE_${credential "session"}@";
  # A secret reference may give its runtime path as a path value.
  assert (builtins.fromJSON (file (evaluated [{idr.agentgateway-server.config.session.key = pathSecret "session-path";}]) "config.json")).config.session.key == "@IDR_INLINE_${credential "session-path"}@";
  assert (lib.head config.backends).policies.backendAuth.key == "@IDR_INLINE_${credential "upstream"}@";
  assert (lib.elemAt config.backends 1).policies.backendAuth.aws.secretAccessKey == "@IDR_INLINE_${credential "upstream"}@";
  assert (named "session").inline && (named "upstream").inline && !(named "provider").inline && !(named "ca").inline;
  assert (named "ca").source == "/run/test-secrets/ca";
  # The token for a CA is a file, though its field is no `file`.
  assert (builtins.fromJSON (file (evaluated [{idr.agentgateway-server.config.caAuthToken = secret "token";}]) "config.json")).config.caAuthToken == "@IDR_SECRETS@/${credential "token"}";
  # Only one that the startup settings hold needs a new process.
  assert (named "session").startup && !(named "provider").startup && !(named "upstream").startup;
  assert lib.length settings.secrets == 4;
  assert settings.overlap && settings.environment == {THREADING_MODE = "thread_per_core";};
  assert lib.sort lib.lessThan service.idr.secrets-reloads == ["test-ca-reload.target" "test-provider-reload.target" "test-session-reload.target" "test-upstream-reload.target"];
  assert failed service == [];
  # Without a thread per core, processes do not overlap.
  assert !(builtins.fromJSON (file (evaluated [{idr.agentgateway-server.threadPerCore = false;}]) "settings.json")).overlap;
  # What a running agentgateway applies does not change the startup settings.
  assert settings.startup == (builtins.fromJSON (file (evaluated [application role {idr.agentgateway-server.routes = [{name = "more";}];}]) "settings.json")).startup;
  assert settings.startup != (builtins.fromJSON (file (evaluated [application role {idr.agentgateway-server.config.workerThreads = 2;}]) "settings.json")).startup;
  assert lib.any (lib.hasInfix "deprecated binds") (only {idr.agentgateway-server.binds = [{port = 80;}];});
  assert lib.any (lib.hasInfix "config.adminAddr") (only {idr.agentgateway-server.config.adminAddr = "localhost:15000";});
  assert lib.any (lib.hasInfix "config.statsAddr") (only {idr.agentgateway-server.config.statsAddr = "unix:/run/stats";});
  assert lib.any (lib.hasInfix "config.xdsAddress") (only {idr.agentgateway-server.config.xdsAddress = "http://xds:9977";});
  assert lib.any (lib.hasInfix "idr-generation-") (only {idr.agentgateway-server.backends = [{name = "idr-generation-0123456789abcdef";}];});
  # A statistics' address that is unset is off, as two processes would share it.
  assert (builtins.fromJSON (file (evaluated [{idr.agentgateway-server.config.statsAddr = null;}]) "config.json")).config.statsAddr == "unix:\${IDR_AGENTGATEWAY_PROCESS}/stats";
  assert (builtins.fromJSON (file (evaluated [{idr.agentgateway-server.config.statsAddr = null;}]) "settings.json")).stats == null;
  assert settings.startup != (builtins.fromJSON (file (evaluated [application role {idr.agentgateway-server.config.modelCatalog = [];}]) "settings.json")).startup;
  assert lib.any (lib.hasInfix "@IDR_") (only {idr.agentgateway-server.routes = [{name = "@IDR_GENERATION@";}];});
  # The application's model reaches the gateway, where the role adds to it;
  # its key is a secret of the gateway's machine, and both are peers.
  assert lib.sort lib.lessThan (map (model: model.name) hubConfig.llm.models) == ["gpt-client" "gpt-twin" "gpt-twin"];
  assert (lib.findFirst (model: (model.id or null) == "client") null hubConfig.llm.models).authorization.rules == ["true"];
  assert lib.all (model: lib.hasPrefix "@IDR_SECRETS@/secret-" model.params.apiKey.file) hubConfig.llm.models;
  assert lib.length (lib.unique (map (model: model.params.apiKey.file) hubConfig.llm.models)) == 3;
  assert (lib.head hubConfig.routes).policies.requestHeaderModifier.set.template == "blue";
  # An ordinary gateway has no Coraza attachment; enabling it for one named
  # route preserves the others and keeps IDR's settings out of native JSON.
  assert !((lib.head hubConfig.routes).policies ? extProc);
  assert failed selected == [];
  assert lib.attrNames defaultSelection == [firstRange secondRange];
  assert defaultSelection.${firstRange}.mode == "block" && !defaultSelection.${firstRange}.requestBody;
  assert defaultSelection.${secondRange}.responseBody;
  assert lib.attrNames replacement == [firstRange];
  assert replacement.${firstRange}.mode == "detect" && replacement.${firstRange}.crs && replacement.${firstRange}.requestBody;
  assert !((selectedNative.llm.policies or {}) ? extProc);
  assert (selectedRoute "external").policies.extProc == {host = "external.mesh:9000";};
  assert lib.all (name: lib.any (message: lib.hasInfix "corazaRoutes" message && lib.hasInfix name message) invalidSelectors) ["missing" "unattached"];
  assert lib.any (message: lib.hasInfix "corazaEndpoints" message && lib.hasInfix "mcp" message) invalidSelectors;
  assert lib.any (message: lib.hasInfix "corazaEndpoints" message && lib.hasInfix "tools" message) invalidEndpointKey;
  assert failed allOff == [] && allOff.idr.coraza.policies == {} && allOff.idr.coraza.callerGroups == {};
  assert (replicas replicaOptIn replicaOptIn).routes.api.mode == "block";
  assert !(builtins.tryEval (builtins.deepSeq (replicas {} replicaOptIn) true)).success;
  assert !(protectedConfig ? coraza);
  assert lib.any (route: route.name == "api" && route.policies ? extProc) protectedConfig.routes;
  assert lib.any (route: route.name == "plain" && !((route.policies or {}) ? extProc)) protectedConfig.routes;
  assert trailerModes
  == {
    buffered = ["send" "skip"];
    bufferedPartial = ["skip" "skip"];
    none = ["skip" "skip"];
  };
  assert failed (corazaGateway protected) == [];
  assert refusedCoraza "must name an existing" {coraza.routes.missing = {};};
  assert refusedCoraza "must name an existing" {
    gateways.default = {
      port = 8080;
      protocol = "TCP";
    };
  };
  assert refusedCoraza "native extProc" {
    routes = [
      {
        name = "api";
        policies.extProc.host = "external.example:9000";
      }
    ];
  };
  assert refusedCoraza "native extProc" {policies = [(nativeProcessor "api")];};
  assert failed (corazaGateway (protected // {policies = [(nativeProcessor "plain")];})) == [];
  assert overlappingTargets == ["all-listeners" "anonymous" "application" "listener" "llm" "mcp"];
  assert refusedCoraza "native extProc" {
    routes = [
      {
        name = "api";
        backends = [{routeGroup = "subroutes";}];
      }
    ];
    routeGroups = [
      {
        name = "subroutes";
        routes = [
          {
            name = "child";
            policies.extProc.host = "external.mesh:9000";
          }
        ];
      }
    ];
  };
  assert lib.length hubSettings.secrets == 4 && lib.all (secret: lib.hasInfix "agentgateway-333333333333-" secret.source) hubSettings.secrets;
  assert hubConfig.gateways.template.port == 8081;
  assert lib.any (recipient: recipient.file == ./configuration.nix && recipient.recipientMachines == ["another-project"]) shared.system.services.client.idr.secrets-recipients;
  assert lib.length shared.system.services.client.idr.secrets-recipients == 1;
  # A reference among a generated source's inputs is refused, also on the
  # gateway's machine.
  assert lib.any (lib.hasInfix "holds secret references") (failed referring.client) && lib.any (lib.hasInfix "holds secret references") (failed referring.gateway);
  assert lib.attrNames hub.idr.mesh.peers == ["333333333333"];
  # The application reaches the ports that LLM and MCP serve on, a listener's
  # by its gateway's, and not the UI's.
  assert map (allowed: allowed.port) hub.idr.mesh.peers."333333333333".activeInbound == [80 8080];
  assert lib.all (allowed: allowed.proto == "tcp") hub.idr.mesh.peers."333333333333".activeInbound;
  # A reference given with `asPath` is a path where agentgateway takes text;
  # the same one without is that text.
  assert (lib.head markingConfig.mcp.targets).stdio.env.TOKEN_FILE == "@IDR_SECRETS@/${credential "token"}";
  assert (lib.head markingConfig.mcp.targets).stdio.args == ["@IDR_INLINE_${credential "token"}@"];
  # The key of OIDC's cookies reaches agentgateway's environment, read by a
  # new process, and rotates with a reload.
  assert (markingSecret "cookie").variable == "OIDC_COOKIE_SECRET" && (markingSecret "cookie").startup && !(markingSecret "cookie").inline;
  assert (markingSecret "token").variable == null;
  assert lib.elem "test-cookie-reload.target" marking.idr.secrets-reloads;
  # Holding a secret of `config` as the key of the cookies too needs a new
  # process, though no content changes.
  assert (builtins.fromJSON (file (evaluated [{idr.agentgateway-server.config.session.key = secret "session";}]) "settings.json")).startup
  != (builtins.fromJSON (file (evaluated [
    {
      idr.agentgateway-server = {
        config.session.key = secret "session";
        oidcCookieSecret = secret "session";
      };
    }
  ]) "settings.json")).startup;
  # `asPath = false` leaves a reference as it is.
  assert (lib.head
    (builtins.fromJSON (file (evaluated [
      {
        idr.agentgateway-server.mcp.targets = [
          {
            name = "tools";
            stdio = {
              cmd = "tools";
              env.TOKEN = secret "token" // {asPath = false;};
            };
          }
        ];
      }
    ]) "config.json")).mcp.targets).stdio.env.TOKEN
  == "@IDR_INLINE_${credential "token"}@";
  assert !(markingConfig ? oidcCookieSecret);
  assert failed marking == [];
  # An application's source with `asPath` is a path on the gateway, and its
  # own reference with `asPath` is refused.
  assert lib.hasPrefix "@IDR_SECRETS@/secret-" (lib.head (builtins.fromJSON (file (markedApplication false).gateway "config.json")).mcp.targets).stdio.env.TOKEN_FILE;
  assert failed (markedApplication false).gateway == [];
  assert lib.any (lib.hasInfix "holds secret references") (failed (markedApplication true).client);
  # A second instance, on another machine, serves the application alike.
  assert file replica "config.json" == file hub "config.json";
  assert file replica "settings.json" == file hub "settings.json";
  assert replica.idr.mesh.peers."333333333333".activeInbound == hub.idr.mesh.peers."333333333333".activeInbound;
  assert lib.attrNames replica.idr.secrets == lib.attrNames hub.idr.secrets;
  assert failed replica == [];
  # On a public domain: the ingress reaches the gateway's port, and forwards
  # there without a limit for a response; the key is a text of the
  # configuration.
  assert public.gateway.idr.mesh.peers."555555555555".activeInbound
  == [
    {
      proto = "tcp";
      port = 8082;
    }
  ];
  assert (builtins.fromJSON (file public.gateway "config.json")).gateways.public.apiKey.keys
  == [
    {
      key = "@IDR_INLINE_${credential "partner"}@";
      allowedModels = ["gpt-5.5"];
    }
  ];
  assert failed public.gateway == [];
  assert lib.any (cluster: cluster.name == "222222222222-llm" && (lib.head (lib.head cluster.load_assignment.endpoints).lb_endpoints).endpoint.address.socket_address.port_value == 8082) public.ingress.idr.envoy.resources.clusters;
  assert lib.any (table: lib.any (host: host.domains == ["llm.example.com"] && (lib.head host.routes).route.timeout == "0s") (table.virtual_hosts or [])) public.ingress.idr.envoy.resources.routes;
  # Without gateways of their own, MCP serves on its fixed port, LLM and MCP
  # on a `default` gateway for HTTP, and TCP routes on one for TCP. LLM with
  # its own TLS serves on its fixed port, and the deprecated port wins.
  assert opened {
    gateways.g.port = 80;
    llm.gateways = ["g"];
    mcp.targets = [];
  }
  == [80 3000];
  assert opened {
    gateways.default.port = 81;
    llm.models = [];
    mcp.targets = [];
  }
  == [81];
  assert opened {
    gateways.default = {
      port = 82;
      protocol = "TCP";
    };
    llm.port = 9000;
    routes = null;
    tcpRoutes = [{name = "t";}];
  }
  == [82 9000];
  assert opened {
    gateways.default.port = 83;
    llm.tls = {
      cert = "/cert.pem";
      key = "/key.pem";
    };
  }
  == [4000];
  assert shared.system.services.client.idr.mesh.peers."222222222222".names == ["api.example.test"];
  # A name that the application calls over HTTPS is on the gateway's
  # certificate, whose authority the application trusts.
  assert shared.system.services.client.idr.mesh.peers."222222222222".trust == ["ca"];
  assert hub.idr.mesh.tls.certificates.agentgateway.names == ["api.example.test"];
  assert failed hub == [] && failed shared.system.services.client == [];
  # A source whose file is no path is refused, not taken for configuration.
  assert lib.any (lib.hasInfix "looks like a secret source") (failed
    (machine {
      client = {
        imports = [top.self.modules.service.agentgateway];
        idr.mesh.id = "333333333333";
        idr.agentgateway = {
          id = "222222222222";
          psk.exec = "printf psk";
          backends = [
            {
              name = "api";
              policies.backendAuth.key.value.file = {
                sopsFile = "provider.enc.json";
                key = "key";
              };
            }
          ];
        };
      };
    })
    .system
    .services
    .client);
  # Only the gateway that the application chose gets its configuration.
  assert lib.any (lib.hasInfix "imports the idr.agentgateway.module") (failed misplaced.gateway);
  assert misplaced.gateway.idr.mesh.peers == {};
  # A data directory goes onto the gateway's state directory.
  assert let
    placed = machine {gateway = gateway [{idr.dataDirs.default.path = "/p1/gateway";}];};
  in
    placed.systemd.services.gateway.unitConfig.RequiresMountsFor
    == [''"/var/lib/private/idr-agentgateway-gateway"'' ''"/p1/gateway"'']
    && lib.any (mount: mount.what == "/p1/gateway/data" && mount.where == "/var/lib/private/idr-agentgateway-gateway") placed.systemd.mounts;
  assert top.idr-lib.meshRange {
    ipv6Prefix = "fd00:1234:5678";
    id = "aaaabbbbcccc";
  }
  == "fd00:1234:5678:aaaa:bbbb:cccc::/96"; true
