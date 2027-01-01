# How idr.authelia becomes Authelia's unit and files, and which mistakes
# evaluation refuses. Evaluated only, but for the result: the derivation in
# which promtool tests the alerts.
{
  top,
  lib,
  system,
}: let
  machineWith = extra: services:
    (top.inputs.nixpkgs.lib.nixosSystem {
      inherit system;
      specialArgs = {inherit (top) inputs;};
      modules = [
        extra
        {
          imports = builtins.attrValues {inherit (top.self.modules.nixos) mesh sops secrets systemd;};
          system.services = services;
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
  machine = machineWith {};
  # A runtime secret reference, as idr.secrets gives.
  secret = name: {
    path = "/run/test-secrets/${name}";
    group = "root";
    reloadTarget = "test-${name}-reload.target";
    restartTarget = "test-${name}-restart.target";
  };
  # Secret bytes that must never reach the store.
  marker = name: "synthetic-${name}-never-in-the-store";
  source = name: {
    exec = "printf %s ${marker name}";
    secrets = {};
  };
  cookies = [
    {
      domain = "example.test";
      authelia_url = "https://auth.example.test";
    }
  ];
  portal = id: extra: {
    imports = [top.self.modules.service.authelia extra];
    idr.mesh.id = id;
    idr.authelia = {
      secrets."storage.encryption_key" = source "storage";
      usersFile = source "users";
      settings = {
        session.cookies = cookies;
        access_control.default_policy = "one_factor";
      };
    };
  };
  evaluated = services: name: (machine services).system.services.${name};
  failed = service: map (assertion: assertion.message) (lib.filter (assertion: !assertion.assertion) service.assertions);
  refuses = text: extra: lib.any (lib.hasInfix text) (failed (evaluated {auth = portal "aaaaaaaaaaaa" extra;} "auth"));
  throws = value: !(builtins.tryEval (builtins.deepSeq value true)).success;
  configText = service: builtins.unsafeDiscardStringContext (builtins.readFile service.configData."authelia.yml".source);

  # Two instances on one machine, one of them below another service, with
  # its users declared one by one.
  both = machine {
    auth = portal "aaaaaaaaaaaa" {};
    outer = {
      process.argv = ["/run/current-system/sw/bin/sleep" "infinity"];
      services.inner = portal "bbbbbbbbbbbb" {
        idr.authelia = {
          usersFile = lib.mkForce null;
          users.alice = {
            displayname = "Alice";
            groups = ["admins"];
            password = source "users";
          };
        };
      };
    };
  };
  first = both.systemd.services.auth;
  second = both.systemd.services.outer-inner;
  secondService = both.system.services.outer.services.inner;

  # Secrets in lists, settings with template syntax, and the ingress.
  oidc = evaluated {
    auth = portal "aaaaaaaaaaaa" {
      imports = [
        {
          idr.authelia.settings.identity_providers.oidc.clients = [
            {
              client_id = "app";
              redirect_uris = ["https://app.example.test/callback"];
            }
          ];
          idr.authelia.settings.identity_providers.oidc.jwks = [
            {
              key_id = "main";
              use = "enc";
              key = secret "jwk-enc";
            }
          ];
        }
      ];
      idr.authelia = {
        secrets."identity_providers.oidc.hmac_secret" = secret "hmac";
        settings = {
          theme = "light";
          default_2fa_method = "totp";
          totp.issuer = "{{ not a template }}";
          session.cookies = [
            {
              domain = "example.test";
              authelia_url = lib.mkForce "https://auth.example.test:8443";
            }
          ];
          identity_providers.oidc = {
            jwks = [
              {
                key_id = "main";
                key = secret "jwk";
              }
            ];
            clients = [
              {
                client_id = "app";
                client_secret = secret "client";
              }
            ];
          };
        };
      };
      idr.envoy.gateways.staff = {
        id = staffId;
        psk.exec = "printf staff-psk";
        ingress.routes = "staff-portal";
      };
      idr.envoy.gateways.public = {
        id = "cccccccccccc";
        psk.exec = "printf psk";
        ingress = {};
      };
    };
  } "auth";
  staffId = "dddddddddddd";
  staff =
    (machine {
      ingress = {
        imports = [oidc.idr.envoy.gateways.staff.module];
        idr.mesh.id = staffId;
      };
    }).system.services.ingress;
  oidcText = configText oidc;
  # The ingress that imports the portal's module, and a route that turns on
  # the authorization filter, which the ingress's connection manager has or
  # lacks.
  ingress = filters:
    evaluated {
      ingress = {
        imports = [top.self.modules.service.envoy oidc.idr.envoy.gateways.public.module];
        idr.mesh.id = "cccccccccccc";
        idr.envoy.resources = {
          listeners = [
            {
              name = "https";
              address.socket_address = {
                address = "::";
                port_value = 8443;
              };
              filter_chains = [
                {
                  name = "all";
                  filters = [
                    {
                      name = "envoy.filters.network.http_connection_manager";
                      typed_config = {
                        "@type" = "type.googleapis.com/envoy.extensions.filters.network.http_connection_manager.v3.HttpConnectionManager";
                        stat_prefix = "https";
                        rds.route_config_name = "https";
                        http_filters =
                          filters
                          ++ [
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
            }
          ];
          routes = [
            {
              name = "https";
              virtual_hosts = [
                {
                  name = "app";
                  domains = ["app.example.test"];
                  routes = [
                    {
                      match.prefix = "/";
                      direct_response.status = 200;
                    }
                  ];
                  typed_per_filter_config."envoy.filters.http.ext_authz" = {
                    "@type" = "type.googleapis.com/envoy.extensions.filters.http.ext_authz.v3.ExtAuthzPerRoute";
                    check_settings = {};
                  };
                }
              ];
            }
          ];
        };
      };
    } "ingress";
  authorizing = {
    name = "envoy.filters.http.ext_authz";
    disabled = true;
    typed_config = {
      "@type" = "type.googleapis.com/envoy.extensions.filters.http.ext_authz.v3.ExtAuthz";
      http_service.server_uri = {
        uri = "aaaaaaaaaaaa.mesh:9091";
        cluster = "aaaaaaaaaaaa-authelia";
        timeout = "1s";
      };
    };
  };
  guarding = ingress [authorizing];
  vhost = lib.findFirst (host: host.name == "aaaaaaaaaaaa-authelia") null (lib.findFirst (table: table.name == "https") {} guarding.idr.envoy.resources.routes).virtual_hosts;
  oidcMachine = machine {auth = portal "aaaaaaaaaaaa" {idr.authelia.settings.identity_providers.oidc.jwks = [{key = secret "jwk";}];};};
  oidcUnit = oidcMachine.systemd.services.auth;
  scalarMachine = machine {
    auth = portal "aaaaaaaaaaaa" {
      idr.authelia.secrets = lib.mkForce {};
      idr.authelia.settings.storage.encryption_key = secret "storage";
    };
  };
  scalarText = configText scalarMachine.system.services.auth;
  scalarUnit = scalarMachine.systemd.services.auth;

  # Data directories, of an instance and of a nested one, beside an instance
  # without one.
  placedWith = extra: auth:
    machineWith extra {
      auth = portal "aaaaaaaaaaaa" auth;
      other = portal "cccccccccccc" {};
      outer = {
        process.argv = ["/run/current-system/sw/bin/sleep" "infinity"];
        services.inner = portal "bbbbbbbbbbbb" {idr.dataDirs.default.path = "/p1/inner";};
      };
    };
  placed = placedWith {idr.mountProviders."/p1/authelia".external = true;} {
    idr.dataDirs.default.path = "/p1/authelia";
    idr.dataDirs.default.requiredMount = true;
  };
  dataFailures = config: lib.filter (lib.hasPrefix "idr.dataDirs") (map (assertion: assertion.message) (lib.filter (assertion: !assertion.assertion) config.assertions));
  refusesData = text: config: lib.any (lib.hasInfix text) (dataFailures config);
  mountUnits = config: lib.attrValues (lib.filterAttrs (name: _: lib.hasSuffix ".mount" name) config.systemd.units);
  binds = config: dataDir: where: lib.any (unit: lib.hasInfix "What=${dataDir}/data\n" unit.text && lib.hasInfix "Where=${where}\n" unit.text && lib.hasInfix "Options=bind\n" unit.text && lib.hasInfix "Requires=idr-data-directory@${lib.removePrefix "-" (lib.replaceStrings ["/"] ["-"] dataDir)}.service\n" unit.text) (mountUnits config);
  requiredMounts = config: unit: config.systemd.services.${unit}.unitConfig.RequiresMountsFor or [];
  rejectsDeprecated = extra:
    refuses "deprecated secret settings" extra
    && throws (evaluated {auth = portal "aaaaaaaaaaaa" extra;} "auth").configData."authelia.yml".source.text;
  # What a collector reads, for these metrics settings.
  metricsWith = metrics: lib.mapAttrs (_: declared: {inherit (declared.tcp) address port path;}) (evaluated {auth = portal "aaaaaaaaaaaa" {idr.authelia.settings.telemetry.metrics = metrics;};} "auth").idr.telemetry.metrics;

  # Instances on a machine with a collector: one with the tests of its alerts,
  # one with overrides, one without metrics, and one whose metrics come from a
  # file.
  measured = {idr.authelia.settings.telemetry.metrics.enabled = true;};
  monitored = machineWith (lib.modules.importApply ../../telemetry/checks/collector.nix {inherit top;}) {
    auth = portal "aaaaaaaaaaaa" {imports = [measured ./alert-tests.nix];};
    adjusted = portal "bbbbbbbbbbbb" {
      imports = [measured];
      idr.telemetry.alerts.idr-authelia.rules = {
        IdrAutheliaRequestsFailing.for = "30m";
        IdrAutheliaOidcSlow.enable = false;
      };
    };
    unmeasured = portal "cccccccccccc" {};
    filed = portal "dddddddddddd" {
      idr.telemetry.metrics.authelia = {
        format = "prometheus";
        file = "/run/filed/metrics.prom";
      };
    };
  };
  # The groups as the rulers get them, with their enabled rules.
  alertGroups = lib.mapAttrs (_: source: source.alerts) monitored.system.services.telemetry-collector.idr.telemetry.collector.inventory.sources;
  alertRules = source: lib.listToAttrs (map (rule: lib.nameValuePair rule.alert rule) alertGroups.${source}.idr-authelia.group.rules);
  promql = import ../../telemetry/checks/promql.nix {inherit lib;};
in
  assert lib.assertMsg (top.self.modules.service ? authelia) "modules.service.authelia must be exported."
  && lib.assertMsg (failed (evaluated {auth = portal "aaaaaaaaaaaa" {};} "auth") == []) "A file-backed instance must evaluate."
  # Isolation: users, state, credentials and configuration of each instance.
  && lib.assertMsg (first.serviceConfig.User == "authelia-auth" && second.serviceConfig.User == "authelia-outer-inner") "Each instance must run as a user of its own, named after its unit."
  && lib.assertMsg (first.serviceConfig.StateDirectory == "authelia-auth" && second.serviceConfig.StateDirectory == "authelia-outer-inner" && secondService.idr.stateDirectories.default == "/var/lib/private/authelia-outer-inner") "Each instance must keep its state apart."
  && lib.assertMsg (lib.all (lib.hasInfix "/run/idr-secrets/svc-outer-inner--") second.serviceConfig.LoadCredential && lib.all (lib.hasInfix "/run/idr-secrets/svc-auth--") first.serviceConfig.LoadCredential) "A nested instance's secrets must be its own, named after its unit."
  && lib.assertMsg (second.environment.AUTHELIA_STORAGE_ENCRYPTION_KEY_FILE == "/run/credentials/outer-inner.service/authelia-storage-encryption-key") "A nested instance must read its credentials from its own unit."
  && lib.assertMsg (lib.hasInfix "/var/lib/authelia-outer-inner/db.sqlite3" (configText secondService) && lib.hasInfix "/run/credentials/outer-inner.service/authelia-users" (configText secondService) && !(lib.hasInfix "authelia-auth" (configText secondService))) "A nested instance's configuration must name only its own files."
  && lib.assertMsg (lib.elem "authelia-users:/run/idr-secrets/svc-outer-inner--authelia-users" second.serviceConfig.LoadCredential) "Users declared one by one must reach Authelia as a file that the machine writes."
  && lib.assertMsg (lib.hasInfix "[::]:9091" (configText secondService) && lib.elem "idr-mesh-netns@outer-inner.service" second.partOf) "Each instance must listen in its own mesh namespace."
  # Secrets stay out of the store, also from configurations with lists.
  && lib.assertMsg (!(lib.any (name: lib.hasInfix (marker name) (configText secondService + builtins.toJSON first.serviceConfig + builtins.toJSON first.environment)) ["storage" "users"])) "No secret bytes may reach the configuration or the unit."
  && lib.assertMsg (lib.hasInfix ''"key":{{ secret "/run/credentials/auth.service/authelia-ref-'' oidcText && lib.hasInfix ''"client_secret":{{ secret "/run/credentials/auth.service/authelia-ref-'' oidcText && !(lib.hasInfix "/run/test-secrets" oidcText)) "Secrets in lists must reach Authelia through its credentials and the template filter."
  && lib.assertMsg (builtins.length oidc.idr.authelia.settings.identity_providers.oidc.clients == 1 && lib.hasInfix ''"redirect_uris":["https://app.example.test/callback"]'' oidcText && builtins.length oidc.idr.authelia.settings.identity_providers.oidc.jwks == 2) "Modules must be able to configure different fields of the same OIDC client, and keys that share a key_id stay apart."
  && lib.assertMsg (scalarUnit.environment.AUTHELIA_STORAGE_ENCRYPTION_KEY_FILE
    == "/run/credentials/auth.service/authelia-storage-encryption-key"
    && lib.elem "authelia-storage-encryption-key:/run/test-secrets/storage" scalarUnit.serviceConfig.LoadCredential
    && lib.elem {
      service = "auth";
      target = "test-storage-restart.target";
    }
    scalarMachine.idr.secrets-restarts
    && !(lib.hasInfix "encryption_key" scalarText)
    && !(scalarUnit.environment ? X_AUTHELIA_CONFIG_FILTERS)) "A scalar secret reference must use _FILE credentials, with no secret or template in YAML."
  && lib.assertMsg (lib.hasInfix ''"issuer":"{{"{{"}} not a template }}"'' oidcText) "Template syntax in the settings must stay text."
  && lib.assertMsg (oidcUnit.environment.X_AUTHELIA_CONFIG_FILTERS == "template" && !(first.environment ? X_AUTHELIA_CONFIG_FILTERS)) "Only a configuration with secrets in lists may use the template filter."
  && lib.assertMsg (lib.any (lib.hasInfix "authelia-start") oidcUnit.serviceConfig.ExecStart && !(lib.any (lib.hasInfix "/bin/authelia") oidcUnit.serviceConfig.ExecStartPre)) "Validation and launch must use the same systemd credential snapshot."
  && lib.assertMsg (lib.any (lib.hasPrefix "authelia-ref-") (map (entry: lib.head (lib.splitString ":" entry)) oidcUnit.serviceConfig.LoadCredential)
    && lib.elem {
      service = "auth";
      target = "test-jwk-restart.target";
    }
    oidcMachine.idr.secrets-restarts) "A secret in the settings must be a credential whose change restarts Authelia."
  # Defaults that the settings leave, and those that they take.
  && lib.assertMsg (lib.hasInfix ''"password_reset":{"disable":true}'' (configText secondService) && lib.hasInfix ''"notifier":{"filesystem"'' (configText secondService)) "A users file must turn off password changes, and a notifier must be there by default."
  && lib.assertMsg (!(lib.hasInfix "db.sqlite3" (configText (evaluated {auth = portal "aaaaaaaaaaaa" {idr.authelia.settings.storage.postgres.address = "tcp://dddddddddddd.mesh:5432";};} "auth")))) "Another database must replace the SQLite default."
  # The ingress: its portal, its cluster and the port it may reach.
  && lib.assertMsg (vhost.domains == ["auth.example.test:8443"] && vhost.request_headers_to_add != [] && lib.elem "x-forwarded-host" vhost.request_headers_to_remove) "The portal must be served at the authority of authelia_url, with forwarded headers that only the ingress sets."
  && lib.assertMsg (lib.head vhost.routes).typed_per_filter_config."envoy.filters.http.ext_authz".disabled "The portal must stay reachable through an ingress with authorization enabled by default."
  && lib.assertMsg (failed guarding == [] && lib.any (cluster: cluster.name == "aaaaaaaaaaaa-authelia") guarding.idr.envoy.resources.clusters) "An ingress that imports the portal's module and has the authorization filter must evaluate."
  && lib.assertMsg (lib.any (lib.hasInfix "which Envoy then skips") (failed (ingress []))) "A protected route on an ingress without the authorization filter must fail evaluation."
  && lib.assertMsg (oidc.idr.mesh.peers.${staffId}.activeInbound
    == oidc.idr.mesh.peers.cccccccccccc.activeInbound
    && lib.any (table: table.name == "staff-portal" && (lib.head table.virtual_hosts).domains == vhost.domains) staff.idr.envoy.resources.routes
    && !(lib.any (table: table.name == "staff-portal") guarding.idr.envoy.resources.routes)) "A named Authelia ingress must get its own portal route table and access to the portal port."
  && lib.assertMsg (oidc.idr.mesh.peers.cccccccccccc.activeInbound
    == [
      {
        proto = "tcp";
        port = 9091;
      }
    ]) "The ingress must reach the portal's port, and only that."
  && lib.assertMsg ((evaluated {auth = portal "aaaaaaaaaaaa" {};} "auth").idr.mesh.peers == {}) "Without an ingress, no peer may reach Authelia."
  && lib.assertMsg (metricsWith {enabled = true;}
    == {
      authelia = {
        address = "127.0.0.1";
        port = 9959;
        path = "/metrics";
      };
    }
    && (metricsWith {
      enabled = true;
      address = "tcp://[::]:9960/";
    })
    .authelia
    == {
      address = "::1";
      port = 9960;
      path = "/";
    }) "A collector must read the metrics where Authelia serves them."
  && lib.assertMsg (metricsWith {}
    == {}
    && metricsWith {
      enabled = true;
      address = "unix:///run/authelia-auth/metrics.sock";
    }
    == {}) "A collector must find no metrics while they are off, or not served over TCP."
  # The alerts on Authelia's own metrics.
  && lib.assertMsg (!((evaluated {auth = portal "aaaaaaaaaaaa" measured;} "auth").idr.telemetry.alerts ? idr-authelia)) "Without a collector, Authelia must have no alerts."
  && lib.assertMsg (lib.mapAttrs (_: alerts: alerts ? idr-authelia) {inherit (alertGroups) auth adjusted unmeasured filed;}
    == {
      auth = true;
      adjusted = true;
      unmeasured = false;
      filed = false;
    }) "Only instances whose metrics a collector scrapes must have alerts."
  && promql.tested "auth" monitored.system.services.auth {inherit (alertGroups.auth) idr-authelia;}
  && lib.assertMsg ((alertRules "adjusted").IdrAutheliaRequestsFailing.for
    == "1800s"
    && lib.attrNames (alertRules "adjusted") == lib.remove "IdrAutheliaOidcSlow" (lib.attrNames (alertRules "auth"))) "An operator's definitions must replace the defaults."
  # Mistakes that evaluation refuses.
  && lib.assertMsg (refuses "storage.encryption_key of service auth is required" {idr.authelia.secrets = lib.mkForce {};}) "A missing storage key must fail evaluation."
  && lib.assertMsg (refuses "as runtime secret references" {idr.authelia.settings.session.secret = "inline";}) "A secret setting written as text must fail evaluation."
  && lib.assertMsg (refuses "defined in both settings and secrets" {idr.authelia.settings.storage.encryption_key = secret "storage";}) "A secret cannot be defined in both settings and secrets."
  && lib.assertMsg (refuses "takes only the settings that Authelia reads from a file" {idr.authelia.secrets.theme = source "theme";}) "A secret for another setting must fail evaluation."
  && lib.assertMsg (refuses "idr sets it from idr.authelia.port" {idr.authelia.settings.server.address = "tcp://:9091/";}) "server.address must fail evaluation."
  && lib.assertMsg (lib.all (settings: refuses "the mesh encrypts" {idr.authelia.settings = settings;}) [
    {server.tls.key = "/run/key";}
    {tls_key = "/run/key";}
    {tls_cert = "/run/cert";}
  ]) "Server TLS and its deprecated names must fail evaluation."
  && lib.assertMsg (lib.all (settings: refuses "trace log level" {idr.authelia.settings = settings;}) [
    {log.level = "trace";}
    {log_level = "trace";}
    {logs_level = "trace";}
  ]) "The trace log level and its deprecated names must fail evaluation."
  && lib.assertMsg (refuses "leave it and authentication_backend.ldap out" {idr.authelia.settings.authentication_backend.ldap.address = "ldaps://ldap.example.test";}) "A users file beside LDAP must fail evaluation."
  && lib.assertMsg (refuses "must stay disabled" {idr.authelia.settings.authentication_backend.password_change.disable = false;}) "Password changes with a users file must fail evaluation."
  && lib.assertMsg (refuses "users or usersFile, not both" {idr.authelia.users.alice.password = source "alice";}) "Users beside a users file must fail evaluation."
  && lib.assertMsg (refuses "not a mesh name" {
    idr.authelia.settings.session.cookies = lib.mkForce [
      {
        domain = "auth.mesh";
        authelia_url = "https://auth.mesh";
      }
    ];
  }) "A mesh name as the cookie domain must fail evaluation."
  && lib.assertMsg (refuses "authelia_url must be an HTTPS URL" {
    idr.authelia.settings.session.cookies = lib.mkForce [
      {
        domain = "example.test";
        authelia_url = "http://auth.example.test";
      }
    ];
  }) "A portal without HTTPS must fail evaluation."
  && lib.assertMsg (refuses "the host of authelia_url must be the domain or below it" {
    idr.authelia.settings.session.cookies = lib.mkForce [
      {
        domain = "example.test";
        authelia_url = "https://auth.example.org";
      }
    ];
  }) "A portal outside its cookie domain must fail evaluation."
  && lib.assertMsg (refuses "give each key as a secret reference" {idr.authelia.settings.identity_providers.oidc.jwks = [{key = "-----BEGIN PRIVATE KEY-----";}];}) "An OIDC key in the store must fail evaluation."
  && lib.assertMsg (refuses "share a key_id: main." {
      idr.authelia.settings.identity_providers.oidc.jwks = [
        {
          key_id = "main";
          key = secret "jwk";
        }
        {
          key_id = "main";
          use = "sig";
          key = secret "jwk-next";
        }
      ];
    }
    && !(lib.any (lib.hasInfix "share a key_id") (failed oidc))) "Keys of one use that share a key_id must fail evaluation, unlike keys of different uses."
  && lib.assertMsg (refuses "must be a digest" {
    idr.authelia.settings.identity_providers.oidc.clients = [
      {
        client_id = "app";
        client_secret = "plaintext";
      }
    ];
  }) "A plaintext client secret must fail evaluation."
  && lib.assertMsg (!(refuses "must be a digest" {
    idr.authelia.settings.identity_providers.oidc.clients = [
      {
        client_id = "app";
        client_secret = "$pbkdf2-sha512$310000$c2FsdA$aGFzaA";
      }
    ];
  })) "A client secret digest must pass."
  && lib.assertMsg (!(refuses "must be a digest" {
    idr.authelia.settings.identity_providers.oidc.clients = [
      {
        client_id = "public";
        public = true;
        client_secret = "";
        token_endpoint_auth_method = "none";
      }
    ];
  })) "A public client may have an explicitly empty secret."
  && lib.assertMsg (rejectsDeprecated {idr.authelia.settings.jwt_secret = "synthetic-jwt";}) "A legacy JWT secret must fail before generating the configuration."
  && lib.assertMsg (rejectsDeprecated {
    idr.authelia.settings.identity_providers.oidc.clients = [
      {
        client_id = "legacy";
        secret = "synthetic-client-secret";
      }
    ];
  }) "A legacy OIDC client secret must fail before generating the configuration."
  && lib.assertMsg (refuses "uses to place secrets" {idr.authelia.settings.theme = "@@idr-authelia-secret-0@@";}) "Text that places secrets must fail evaluation."
  && lib.assertMsg (refuses "serves Authelia's portal" {
    idr.authelia.settings.session.cookies = lib.mkForce [];
    idr.envoy.gateways.public = {
      id = "cccccccccccc";
      psk.exec = "printf psk";
      ingress = {};
    };
  }) "An ingress without a portal URL must fail evaluation."
  && lib.assertMsg ((builtins.fromJSON (configText (evaluated {
      auth = {
        imports = [
          (portal "aaaaaaaaaaaa" {})
          {
            idr.authelia.settings.access_control.rules = lib.mkAfter [
              {
                _id = "a";
                domain = ["a.example.test"];
              }
            ];
          }
          {
            idr.authelia.settings.access_control.rules = lib.mkBefore [
              {
                domain = ["b.example.test"];
                policy = "bypass";
              }
            ];
          }
          {
            idr.authelia.settings.access_control.rules = [
              {
                _id = "a";
                policy = "deny";
              }
            ];
          }
        ];
      };
    } "auth"))).access_control.rules
    == [
      {
        domain = ["b.example.test"];
        policy = "bypass";
      }
      {
        domain = ["a.example.test"];
        policy = "deny";
      }
    ]) "Rules merge by _id, keep their explicit order, and render without metadata."
  # Data directories.
  && lib.assertMsg (dataFailures placed == [] && binds placed "/p1/authelia" "/var/lib/private/authelia-auth" && binds placed "/p1/inner" "/var/lib/private/authelia-outer-inner") "A data directory must be bind-mounted onto its instance's state directory, also below another service."
  && lib.assertMsg (requiredMounts placed "auth" == [''"/var/lib/private/authelia-auth"'' ''"/p1/authelia"''] && requiredMounts placed "outer-inner" == [''"/var/lib/private/authelia-outer-inner"'' ''"/p1/inner"'']) "An instance must start after its data directory's bind."
  && lib.assertMsg (placed.systemd.services."idr-data-directory@p1-authelia".unitConfig.AssertPathIsMountPoint == ["/p1/authelia"]) "An instance that requires its data directory to be mounted must check it before preparing the directory."
  && lib.assertMsg (refusesData "must be its path or an ancestor" (placedWith {} {
    idr.dataDirs.default.path = "/p1/authelia";
    idr.dataDirs.default.requiredMount = "/elsewhere";
  })) "A data directory's mount point must contain the data directory."
  && lib.assertMsg (requiredMounts placed "outer" == [] && requiredMounts placed "other" == [] && !(binds placed "/p1/authelia" "/var/lib/private/authelia-other") && mountUnits both == mountUnits (machine {})) "Services without a data directory must stay as they are."
  && lib.assertMsg (lib.all (path: throws (placedWith {} {idr.dataDirs.default.path = path;}).system.services.auth.idr.dataDirs.default.path) ["p1/authelia" "/p1/./authelia" "/p1//authelia" "/p1/authelia/" "/" builtins.storeDir "${builtins.storeDir}/authelia"]) "A data directory must be an absolute path in normal form outside the store."
  && lib.assertMsg (lib.all (path: throws (placedWith {} {idr.dataDirs.default.path = path;}).system.services.auth.idr.dataDirs.default.path) ["/p1/$data" "/p1/données"]) "A data directory must use characters that the systemd mount unit can represent literally."
  && lib.assertMsg (refusesData "must neither be shared" (placedWith {} {idr.dataDirs.default.path = "/p1/inner";})) "Two services must not share a data directory."
  && lib.assertMsg (refusesData "must neither be shared" (placedWith {} {idr.dataDirs.default.path = "/p1/inner/auth";})) "A data directory must not lie inside another's."
  && lib.assertMsg (refusesData "must neither be shared" (placedWith {} {idr.dataDirs.default.path = "/var/lib";})) "A data directory must not hold a state directory."
  && lib.assertMsg (refusesData "names no state directory" (machine {
    outer = {
      process.argv = ["/run/current-system/sw/bin/sleep" "infinity"];
      idr.dataDirs.default.path = "/p1/outer";
    };
  })) "A data directory needs a module that names its state directory."
  && lib.assertMsg (refusesData "none of its units keeps its state" (placedWith {} {
    idr.dataDirs.default.path = "/p1/authelia";
    idr.stateDirectories.default = lib.mkForce "/var/lib/private/elsewhere";
  })) "A state directory that no unit keeps its state in must be refused."
  && lib.assertMsg (refusesData "something else mounts" (placedWith {
    fileSystems."/var/lib/private/authelia-auth" = {
      device = "/dev/disk/by-label/authelia";
      fsType = "ext4";
    };
  } {idr.dataDirs.default.path = "/p1/authelia";})) "A state directory mounted otherwise must be refused.";
    promql.verification monitored
