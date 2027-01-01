# How idr.grafana becomes Grafana's unit and files, which mistakes
# evaluation refuses, and the build that starts Grafana with its
# configuration: it passes for the example and refuses a data source
# without its plugin. The alerts on Grafana's own metrics, which promtool
# tests.
top: {lib, ...}: {
  perSystem = {
    pkgs,
    system,
    ...
  }: let
    machineWith = machineOf [];
    machineOf = extra: services:
      (top.inputs.nixpkgs.lib.nixosSystem {
        inherit system;
        specialArgs = {inherit (top) inputs;};
        modules = [
          {
            imports = builtins.attrValues {inherit (top.self.modules.nixos) mesh sops secrets systemd telemetry;} ++ extra;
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
    # Secret bytes that must never reach the store.
    marker = name: "synthetic-${name}-never-in-the-store";
    source = name: {
      exec = "printf %s ${marker name}";
      secrets = {};
    };
    psk = source "psk";
    grafanaId = "aaaaaaaaaaaa";
    ids = {
      loki = "bbbbbbbbbbbb";
      mimir = "cccccccccccc";
      tempo = "dddddddddddd";
      pyroscope = "eeeeeeeeeeee";
      alertmanager = "ffffffffffff";
    };
    dashboard = builtins.toFile "node.json" (builtins.toJSON {
      uid = "node";
      id = 7;
      title = "Node";
      __inputs = [
        {
          name = "DS_METRICS";
          type = "datasource";
          pluginId = "prometheus";
        }
      ];
      templating.list = [
        {
          type = "datasource";
          name = "DS_METRICS";
          query = "prometheus";
        }
      ];
      panels = [
        {
          type = "timeseries";
          title = "Load";
          datasource = {
            type = "prometheus";
            uid = "\${DS_METRICS}";
          };
          targets = [{expr = "node_load1";}];
        }
        {
          type = "logs";
          title = "Journal";
          datasource = {
            type = "loki";
            uid = "$logs";
          };
        }
      ];
    });
    publicReceiverSecret =
      pkgs.testers.testBuildFailure
      (machineWith {
        grafana = grafana ({config, ...}: {
          idr.grafana.provision.alerting.contactPoints = lib.mkForce [
            {
              name = "operators";
              receivers = [
                {
                  uid = "operators-hook";
                  type = "webhook";
                  settings = {
                    url = "https://alerts.example.test/hook";
                    username = config.idr.secrets.hook-password;
                  };
                }
              ];
            }
          ];
        });
      }).system.services.grafana.idr.grafana.provisioning.bundle;
    # A dashboard of the schema v2, with a query on its input.
    dashboardV2 = builtins.toFile "overview.json" (builtins.toJSON dashboardV2Model);
    dashboardV2Model = {
      apiVersion = "dashboard.grafana.app/v2beta1";
      kind = "Dashboard";
      metadata.name = "ignored";
      spec = {
        title = "Overview";
        cursorSync = "Off";
        elements.load = {
          kind = "Panel";
          spec = {
            id = 1;
            title = "Load";
            description = "";
            links = [];
            data = {
              kind = "QueryGroup";
              spec = {
                queries = [
                  {
                    kind = "PanelQuery";
                    spec = {
                      refId = "A";
                      hidden = false;
                      query = {
                        kind = "DataQuery";
                        group = "prometheus";
                        version = "v0";
                        datasource.name = "\${metrics}";
                        spec.expr = "node_load1";
                      };
                    };
                  }
                ];
                transformations = [];
                queryOptions = {};
              };
            };
            vizConfig = {
              kind = "VizConfig";
              group = "timeseries";
              version = "";
              spec = {
                options = {};
                fieldConfig = {
                  defaults = {};
                  overrides = [];
                };
              };
            };
          };
        };
        layout = {
          kind = "GridLayout";
          spec.items = [
            {
              kind = "GridLayoutItem";
              spec = {
                x = 0;
                y = 0;
                width = 12;
                height = 8;
                element = {
                  kind = "ElementReference";
                  name = "load";
                };
              };
            }
          ];
        };
        timeSettings = {
          from = "now-6h";
          to = "now";
          autoRefresh = "";
          autoRefreshIntervals = [];
          fiscalYearStartMonth = 0;
          hideTimepicker = false;
        };
      };
    };

    grafana = extra: {config, ...}: {
      imports = [top.self.modules.service.grafana extra];
      idr.mesh.id = grafanaId;
      idr.secrets = {
        secret-key = source "secret-key";
        oidc-client = source "oidc-client";
        basic-auth = source "basic-auth";
        hook-password = source "hook-password";
      };
      idr.envoy.gateways.public = {
        id = "999999999999";
        inherit psk;
        ingress = {};
      };
      idr.grafana = {
        datasources = lib.mapAttrs (kind: id:
          {
            inherit kind id psk;
            tenant = "main$1";
          }
          // lib.optionalAttrs (kind == "loki") {
            settings.correlations = [
              {
                targetUID = "tempo";
                label = "Trace";
                type = "query";
                config = {
                  field = "trace_id";
                  target.query = "\${__value.raw}";
                };
              }
            ];
          })
        ids;
        folders = {
          fleet.title = "Fleet";
          mesh = {
            title = "Mesh";
            parent = "fleet";
            permissions = [
              {
                role = "Viewer";
                permission = "View";
              }
            ];
          };
        };
        dashboards = {
          node = {
            file = dashboard;
            folder = "fleet";
            inputs = {
              DS_METRICS.datasources = ["mimir"];
              logs = {
                datasources = ["loki" "logs-archive"];
                label = "Logs";
              };
            };
          };
          overview = {
            file = dashboardV2;
            folder = null;
            inputs.metrics.datasources = ["mimir"];
            constants.source = "host";
          };
        };
        provision.alerting = {
          templates = [
            {
              orgId = 1;
              name = "summary";
              template = ''{{ define "summary" }}{{ .Status }}{{ end }}'';
            }
          ];
          contactPoints = [
            {
              orgId = 1;
              name = "operators";
              receivers = [
                {
                  uid = "operators-hook";
                  type = "webhook";
                  settings = {
                    url = "https://alerts.example.test/hook";
                    password = config.idr.secrets.hook-password;
                  };
                }
              ];
            }
          ];
          groups = [
            {
              orgId = 1;
              name = "nodes";
              folder = "Fleet";
              interval = "1m";
              rules = [
                {
                  uid = "node-load";
                  title = "NodeLoad";
                  condition = "A";
                  data = [
                    {
                      refId = "A";
                      relativeTimeRange = {
                        from = 600;
                        to = 0;
                      };
                      datasourceUid = "mimir";
                      model = {
                        refId = "A";
                        expr = "vector(1)";
                      };
                    }
                  ];
                  for = "5m";
                }
                {
                  uid = "node-load-record";
                  title = "NodeLoadRecord";
                  condition = "A";
                  data = [
                    {
                      refId = "A";
                      relativeTimeRange = {
                        from = 600;
                        to = 0;
                      };
                      datasourceUid = "mimir";
                      model = {
                        refId = "A";
                        expr = "vector(1)";
                      };
                    }
                  ];
                  record = {
                    metric = "node_load:record";
                    from = "A";
                    targetDatasourceUid = "mimir";
                  };
                }
              ];
            }
          ];
        };
        provision.datasources.datasources = [
          {
            uid = "logs-archive";
            name = "Archive";
            type = "loki";
            url = "http://bbbbbbbbbbbb.mesh:3100";
            basicAuth = true;
            basicAuthUser = "archive";
            secureJsonData.basicAuthPassword = config.idr.secrets.basic-auth;
          }
        ];
        settings = {
          app_mode = "production";
          # Settings that the build's start of Grafana must override: they
          # would refuse its requests.
          server = {
            root_url = "https://grafana.example.test/";
            domain = "grafana.example.test";
            enforce_domain = true;
          };
          auth.disable_login = true;
          security.secret_key = config.idr.secrets.secret-key;
          users.login_hint = "name; or #e-mail";
          "auth.generic_oauth" = {
            enabled = true;
            client_id = "grafana";
            client_secret = config.idr.secrets.oidc-client;
            role_attribute_path = "contains(groups[*], 'admins') && 'Admin' || 'Viewer'";
          };
        };
      };
    };
    # A backend that imports the module of a data source.
    backendOf = datasources: kind: id: extra: {
      imports = [
        datasources.${kind}.module
        {
          options.idr.${kind} = {
            port = lib.mkOption {default = 3100;};
            # A store's settings, which its query gateway reads.
            settings = lib.mkOption {
              type = lib.types.attrsOf lib.types.anything;
              default = {};
            };
          };
        }
        extra
      ];
      idr.mesh.id = id;
      process.argv = ["/run/current-system/sw/bin/sleep" "infinity"];
    };
    backend = backendOf machine.system.services.grafana.idr.grafana.datasources;

    machine = machineWith {grafana = grafana {};};
    service = machine.system.services.grafana;
    otherReplica = (machineWith {other = grafana {idr.grafana.settings.log.level = "error";};}).system.services.other;
    unit = machine.systemd.services.grafana;
    failed = service: map (assertion: assertion.message) (lib.filter (assertion: !assertion.assertion) service.assertions);
    refuses = text: extra: lib.any (lib.hasInfix text) (failed (machineWith {grafana = grafana extra;}).system.services.grafana);
    refusesBackend = text: services: lib.any (lib.hasInfix text) (failed (machineWith ({grafana = grafana {};} // services)).system.services.logs);

    iniText = builtins.readFile (lib.last service.process.argv);
    provisioner = machine.systemd.services.grafana-provision;
    datasourcesFileOf = unit: lib.head (lib.splitString " " (lib.last (lib.splitString " --datasources " unit.serviceConfig.ExecStart)));
    datasourcesText = builtins.readFile (datasourcesFileOf provisioner);

    datasources = (builtins.fromJSON datasourcesText).datasources;
    entry = uid: lib.head (lib.filter (datasource: datasource.uid == uid) datasources);
    credentials = "/run/credentials/grafana.service";
    has = text: lib.hasInfix text iniText;
    correlation = [{key = "source";} {key = "machine";}];
    # A secret under a key that names a file.
    ldapIni = builtins.readFile (lib.last (machineWith {grafana = grafana ({config, ...}: {idr.grafana.settings."auth.ldap".config_file = config.idr.secrets.basic-auth;});}).system.services.grafana.process.argv);

    loki = machineWith {
      grafana = grafana {};
      logs = backend "loki" ids.loki {};
    };
    # Grafana with the stores of its logs and alerts, which import the
    # modules of their data sources and of those that `more` names.
    storesWith = extra: more: let
      result = machineWith {
        grafana = grafana extra;
        logs = backendOf datasources "loki" ids.loki {imports = map (name: datasources.${name}.module) more;};
        alerts = {
          imports = [top.self.modules.service.alertmanager datasources.alertmanager.module];
          idr.mesh.id = ids.alertmanager;
        };
      };
      inherit (result.system.services.grafana.idr.grafana) datasources;
    in
      result;
    # Every data source behind a query gateway that asks for its password,
    # as several organizations need them.
    queryIds = lib.mapAttrs (_: id: "${builtins.substring 0 11 id}0") ids;
    guarded = {
      idr.grafana = {
        provisioning.organizations = ["second"];
        datasources =
          lib.mapAttrs (kind: queryGateway: {
            inherit queryGateway;
            tenant = lib.mkForce "main";
            password = source "query-password-${kind}";
            settings.jsonData.timeout = 30;
          })
          queryIds;
      };
    };
    # Another data source of the logs, as the first one but for its password.
    second = extra: {
      imports = [guarded];
      idr.grafana.datasources.logs-second =
        {
          kind = "loki";
          id = ids.loki;
          inherit psk;
          tenant = "main";
        }
        // extra;
    };
    guardedMachine = storesWith guarded [];
    guardedServices = guardedMachine.system.services;
    guardedGrafana = guardedServices.grafana;
    guardedEntry = uid: lib.head (lib.filter (datasource: datasource.uid == uid) guardedGrafana.idr.grafana.provision.datasources.datasources);
    logsGateway = guardedServices.logs.services.query-gateway;
    alertsGateway = guardedServices.alerts.services.query-gateway;
    # A gateway that asks for no password, as one organization can use it.
    open =
      (storesWith {
          idr.grafana.datasources.loki = {
            queryGateway = queryIds.loki;
            tenant = lib.mkForce "main";
          };
        }
        []).system.services;
    basicAuth = "envoy.filters.http.basic_auth";
    router = "envoy.filters.http.router";
    tableOf = gateway: name: lib.head (lib.filter (table: table.name == name) gateway.idr.envoy.resources.routes);
    filtersOf = gateway: name: (lib.head (lib.head (lib.head (lib.filter (listener: listener.name == name) gateway.idr.envoy.resources.listeners)).filter_chains).filters).typed_config.http_filters;
    allowedBy = table: lib.sort lib.lessThan (map (route: "${(lib.head route.match.headers).string_match.exact} ${route.match.path or route.match.safe_regex.regex}") (lib.head table.virtual_hosts).routes);
    refusesStore = text: extra: more: lib.any (lib.hasInfix text) (failed (storesWith extra more).system.services.logs);
    # The ingress, with the route table that Grafana's module adds to.
    gatewayFor = service: extra:
      (machineWith {
        grafana = grafana {};
        ingress = {
          imports = [top.self.modules.service.envoy service.idr.envoy.gateways.public.module extra];
          idr.mesh.id = "999999999999";
          idr.envoy.resources.listeners = [
            {
              name = "https";
              address.socket_address = {
                address = "::";
                port_value = 443;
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
            }
          ];
        };
      })
      .system
      .services
      .ingress;
    gateway = gatewayFor service {};
    hostOf = gateway: name: lib.head (lib.filter (host: host.name == name) (lib.concatMap (table: table.virtual_hosts) (lib.filter (table: table.name == "https") gateway.idr.envoy.resources.routes)));

    # Grafana below a path, on a host that it shares with another application.
    subPathMachine = machineWith {
      grafana = grafana {
        idr.grafana.settings.server.root_url = lib.mkForce "https://example.test/grafana";
        idr.grafana.virtualHost = "apps";
      };
    };
    subPath = subPathMachine.system.services.grafana;
    subPathIni = builtins.readFile (lib.last subPath.process.argv);
    subPathGateway = gatewayFor subPath {
      idr.envoy.resources.routes = [
        {
          name = "https";
          virtual_hosts = [
            {
              name = "apps";
              domains = ["example.test"];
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
    };

    replicas = {
      idr.grafana = {
        replicas = {
          enable = true;
          inherit psk;
        };
      };
    };
    machineWithReplica = extra:
      machineWith {grafana = grafana {imports = [replicas extra];};};
    replicaWith = extra: (machineWithReplica extra).system.services.grafana;
    replicaMachine = machineWithReplica ({config, ...}: {
      idr.secrets.database-password = source "database-password";
      idr.secrets.cache = source "cache";
      idr.grafana = {
        settings = {
          remote_cache = {
            type = "redis";
            connstr = config.idr.secrets.cache;
          };
          server.root_url = lib.mkForce "https://grafana.example.test/grafana/";
          database = {
            type = "postgres";
            host = "localhost:5432";
            name = "grafana";
            user = "grafana";
            ssl_mode = "disable";
            password = config.idr.secrets.database-password;
          };
        };
      };
    });
    replica = replicaMachine.system.services.grafana;
    replicaIni = builtins.readFile (lib.last replica.process.argv);
    replicaDatasources = lib.importJSON (datasourcesFileOf replicaMachine.systemd.services.grafana-provision);
    replicaGateway = gatewayFor replica {};
    replicaViaUrl = replicaWith {
      idr.grafana.settings = {
        database.url = "postgres://grafana@localhost:5432/grafana";
        unified_alerting.ha_listen_address = "[fd00::1]:19094";
      };
    };
    replicaViaUrlIni = builtins.readFile (lib.last replicaViaUrl.process.argv);
    credentialUrlMachine = machineWithReplica ({config, ...}: {
      idr.secrets.database-url = source "database-url";
      idr.grafana.settings.database = {
        type = "postgres";
        url = config.idr.secrets.database-url;
      };
    });
    replicaViaCredential = credentialUrlMachine.system.services.grafana;
    replicaWithoutAlerting = replicaWith {
      idr.grafana.settings = {
        database.type = "postgres";
        unified_alerting.enabled = false;
      };
    };
    refusesReplica = text: extra: refuses text {imports = [replicas extra];};
    gossipPorts = port: [
      {
        proto = "tcp";
        inherit port;
      }
      {
        proto = "udp";
        inherit port;
      }
    ];

    # A data source whose plugin Grafana lacks, which the build refuses.
    pluginless =
      (machineWith {
        grafana = grafana {
          idr.grafana.provision.datasources.datasources = [
            {
              uid = "clickhouse";
              name = "ClickHouse";
              type = "grafana-clickhouse-datasource";
            }
          ];
        };
      })
      .system
      .services
      .grafana;
    refused = pkgs.testers.testBuildFailure pluginless.configData."grafana.ini".source;
    # A dashboard of the schema v2 with a field that the schema lacks, which
    # Grafana refuses.
    refusedResources =
      pkgs.testers.testBuildFailure
      (machineWith {
        grafana = grafana {
          idr.grafana.dashboards.overview.file = lib.mkForce (builtins.toFile "broken.json" (builtins.toJSON (lib.recursiveUpdate dashboardV2Model {spec.refreshEvery = "1m";})));
        };
      }).system.services.grafana.idr.grafana.provisioning.bundle;

    # A machine with a collector: Grafana with the tests of its alerts, one
    # with overrides and one without metrics.
    monitored = machineOf [(lib.modules.importApply ../../telemetry/checks/collector.nix {inherit top;})] (lib.mapAttrs (_: {
        id,
        extra,
      }: {config, ...}: {
        imports = [top.self.modules.service.grafana extra];
        idr.mesh.id = id;
        idr.secrets.secret-key = source "secret-key";
        idr.grafana.settings.security = {
          secret_key = config.idr.secrets.secret-key;
          disable_initial_admin_creation = true;
        };
      }) {
        grafana = {
          id = "111111111111";
          extra = ./alert-tests.nix;
        };
        adjusted = {
          id = "222222222222";
          extra.idr.telemetry.alerts.idr-grafana.rules = {
            IdrGrafanaRequestsFailing.for = "30m";
            IdrGrafanaDashboardsSlow.enable = false;
          };
        };
        unmeasured = {
          id = "333333333333";
          extra.idr.grafana.settings.metrics.enabled = false;
        };
      });
    # The groups as the rulers get them, with their enabled rules.
    alertGroups = lib.mapAttrs (_: source: source.alerts) monitored.system.services.telemetry-collector.idr.telemetry.collector.inventory.sources;
    alertRules = source: lib.listToAttrs (map (rule: lib.nameValuePair rule.alert rule) alertGroups.${source}.idr-grafana.group.rules);
    promql = import ../../telemetry/checks/promql.nix {inherit lib;};
  in {
    checks.grafana-evaluation = assert lib.assertMsg (failed service == []) "The example must evaluate: ${lib.concatStringsSep "; " (failed service)}";
    # grafana.ini: idr's settings and defaults.
    assert lib.assertMsg (lib.hasPrefix "app_mode = production\n" iniText) "Settings outside a section must come first.";
    assert lib.assertMsg (lib.all has [
      "[server]\ndomain = grafana.example.test\nenforce_domain = true\nhttp_port = 3000\nroot_url = https://grafana.example.test/\n"
      "\n[log]\nmode = console\n"
      "\n[log.console]\nformat = json\n"
      "reporting_enabled = false\n"
      "check_for_updates = false\n"
      "preinstall_disabled = true\n"
      "news_feed_enabled = false\n"
      "external_enabled = false\n"
      "disable_gravatar = true\n"
      "cookie_secure = true\n"
      "high_availability = false\n"
      "data = /var/lib/grafana-grafana\n"
      "logs = /var/lib/grafana-grafana/log\n"
    ]) "grafana.ini must hold idr's settings and defaults:\n${iniText}";
    assert lib.assertMsg (!(has "http_addr") && !(has "protocol")) "Grafana listens on every address with plain HTTP.";
    # With OAuth there is no admin with a password, and no login form.
    assert lib.assertMsg (lib.all has ["disable_initial_admin_creation = true\n" "disable_login_form = true\n" "[auth.basic]\nenabled = false\n"]) "OAuth must turn the admin and the login form off.";
    # Values that go-ini would cut or trim are quoted.
    assert lib.assertMsg (has "login_hint = `name; or #e-mail`\n" && has "role_attribute_path = contains(groups[*], 'admins') && 'Admin' || 'Viewer'\n") "Values with comment characters must be quoted, others not.";
    # Secrets: credentials of the unit, read by Grafana as files.
    assert lib.assertMsg (lib.length unit.serviceConfig.LoadCredential == 3 && lib.all (entry: builtins.match "grafana-[0-9a-f]{16}:/run/idr-secrets/svc-grafana--.*" entry != null) unit.serviceConfig.LoadCredential) "Each secret must be a credential: ${toString unit.serviceConfig.LoadCredential}";
    assert lib.assertMsg (builtins.match ".*\nsecret_key = \\$__file\\{${credentials}/grafana-[0-9a-f]{16}}\n.*" iniText != null) "secret_key must be read from its credential.";
    assert lib.assertMsg (builtins.match ".*\nclient_secret = \\$__file\\{${credentials}/grafana-[0-9a-f]{16}}\n.*" iniText != null) "The OIDC client secret must be read from its credential.";
    assert lib.assertMsg (lib.all (name: !(lib.hasInfix (marker name) (iniText + datasourcesText))) ["secret-key" "oidc-client" "basic-auth" "hook-password" "psk"]) "No secret may enter the store.";
    assert lib.assertMsg (builtins.match ".*\n\\[auth.ldap]\nconfig_file = ${credentials}/grafana-[0-9a-f]{16}\n.*" ldapIni != null) "Under a key that names a file, a secret must be the path of its credential.";
    assert lib.assertMsg (lib.length service.idr.secrets-used == 4 && lib.length service.idr.secrets-restarts == 3 && lib.length service.idr.secrets-restarts-units.provision == 1) "Grafana's secrets must be used and restart it, and those of the API its provisioner.";
    assert lib.assertMsg (lib.length provisioner.serviceConfig.LoadCredential == 3 && lib.all (name: lib.any (lib.hasInfix name) provisioner.serviceConfig.LoadCredential) ["hook-password" "basic-auth" "secret-key"]) "The provisioner must read the secrets of its declaration as credentials.";
    # Only a provisioning secret is checked for `$` when Grafana starts.
    assert lib.assertMsg (
      let
        checks = lib.filter (lib.hasInfix "grafana-provisioning-secrets") unit.serviceConfig.ExecStartPre;
      in
        lib.length checks == 1 && lib.hasInfix "/run/idr-secrets/svc-grafana--basic-auth" (lib.head checks) && !(lib.hasInfix "secret-key" (lib.head checks))
    ) "The provisioning secret must be checked at start.";
    # The data sources.
    assert lib.assertMsg (lib.sort lib.lessThan (map (datasource: datasource.uid) datasources) == ["alertmanager" "logs-archive" "loki" "mimir" "pyroscope" "tempo"]) "All data sources must be provisioned.";
    assert lib.assertMsg ((builtins.fromJSON datasourcesText).prune) "Removed data sources must be removed.";
    assert lib.assertMsg ((entry "loki").url == "http://bbbbbbbbbbbb.mesh:3100" && (entry "mimir").url == "http://cccccccccccc.mesh:8080/prometheus" && (entry "tempo").url == "http://dddddddddddd.mesh:3200" && (entry "pyroscope").url == "http://eeeeeeeeeeee.mesh:4040" && (entry "alertmanager").url == "http://ffffffffffff.mesh:9093") "Each kind must have its URL.";
    assert lib.assertMsg (lib.all (uid: (entry uid).jsonData.httpHeaderName1 == "X-Scope-OrgID" && (entry uid).secureJsonData.httpHeaderValue1 == "main$$1") (lib.attrNames ids)) "Each data source must send its tenant, with `$` doubled.";
    assert lib.assertMsg ((entry "mimir").type == "prometheus" && (entry "pyroscope").type == "grafana-pyroscope-datasource" && (entry "alertmanager").jsonData.implementation == "prometheus") "Each kind must have its plugin's type.";
    assert lib.assertMsg (
      let
        tempo = (entry "tempo").jsonData;
      in
        tempo.tracesToLogsV2
        == {
          datasourceUid = "loki";
          filterByTraceID = true;
          tags = correlation;
        }
        && tempo.tracesToMetrics
        == {
          datasourceUid = "mimir";
          tags = correlation;
        }
        && tempo.tracesToProfiles
        == {
          datasourceUid = "pyroscope";
          tags = correlation;
        }
    ) "Traces must link to logs, metrics and profiles by source and machine.";
    assert lib.assertMsg ((lib.head (entry "loki").jsonData.derivedFields).url
      == "$${__value.raw}"
      && (entry "mimir").jsonData.exemplarTraceIdDestinations
      == [
        {
          name = "trace_id";
          datasourceUid = "tempo";
        }
      ]) "Logs and metrics must link to traces.";
    assert lib.assertMsg ((entry "logs-archive").secureJsonData.basicAuthPassword == "$__file{${credentials}/${lib.head (lib.splitString ":" (lib.findFirst (lib.hasInfix "basic-auth") "" unit.serviceConfig.LoadCredential))}}") "A provisioning secret must be read from its credential.";
    # Plugins of the declared kinds.
    assert lib.assertMsg (lib.sort lib.lessThan (builtins.attrNames (builtins.readDir (lib.head (builtins.match ".*\nplugins = ([^\n]*)\n.*" iniText)))) == ["grafana-pyroscope-datasource" "loki" "prometheus" "tempo"]) "The plugins of the declared kinds must be installed.";
    # The provisioner: a unit of the workload that applies the declaration
    # while the service follows it, signed in with a key of each start.
    assert lib.assertMsg (service.idr.mesh.units == ["provision"] && service.idr.mesh.leases == ["provisioning"] && provisioner.serviceConfig.Type == "notify" && provisioner.serviceConfig.User == unit.serviceConfig.User && lib.hasInfix " -- " provisioner.serviceConfig.ExecStart && lib.hasInfix "/run/idr-mesh/shared/${grafanaId}/provisioning.json" provisioner.serviceConfig.ExecStart) "The provisioner must run beside Grafana as its user, and follow the mesh's declaration.";
    assert lib.assertMsg (lib.all has ["[auth.jwt]\n" "header_name = X-Idr-Provisioner\n" "jwk_set_file = /run/grafana-grafana/provision/jwks.json\n" "allow_assign_grafana_admin = true\n" "provisioning = /run/grafana-grafana/provisioning\n"]) "Grafana must verify the provisioner's tokens and read the provisioning files that it writes.";
    assert lib.assertMsg (machine.systemd.units."grafana.service".text == (machineWith {grafana = grafana {idr.grafana.dashboards.node.allowEdits = true;};}).systemd.units."grafana.service".text && machine.systemd.units."grafana-provision.service".text != (machineWith {grafana = grafana {idr.grafana.dashboards.node.allowEdits = true;};}).systemd.units."grafana-provision.service".text) "A changed dashboard must leave Grafana's configuration as it is.";
    assert lib.assertMsg (!(lib.hasInfix "node.json" (toString unit.serviceConfig.ExecStart)) && lib.all (datasource: !(datasource ? version) && !(datasource ? correlations)) datasources) "Dashboards must not be part of Grafana's unit, and data sources take their version from the generation and their correlations from the API.";
    # The unit.
    assert lib.assertMsg (unit.serviceConfig.Type == "exec" && unit.serviceConfig.TimeoutStartSec == "infinity" && unit.serviceConfig.DynamicUser && unit.serviceConfig.StateDirectory == "grafana-grafana" && lib.hasInfix "/api/health" (lib.head unit.serviceConfig.ExecStartPost)) "Grafana's unit must wait for it to answer.";
    assert lib.assertMsg (service.idr.mesh.healthChecks.ready.http.path == "/api/health") "The mesh must check Grafana's health.";
    assert lib.assertMsg (service.idr.telemetry.metrics.grafana.tcp.port == 3000 && service.idr.telemetry.metrics.grafana.format == "prometheus") "Grafana must declare its metrics.";
    # The mesh: Grafana's peers, the ingress's port, and the ingress's route table.
    assert lib.assertMsg (lib.all (id: service.idr.mesh.peers ? ${id}) (lib.attrValues ids)
      && service.idr.mesh.peers."999999999999".activeInbound
      == [
        {
          proto = "tcp";
          port = 3000;
        }
      ]) "Grafana must peer with its backends, and open its port to the ingress only.";
    assert lib.assertMsg (lib.all (id: service.idr.mesh.peers.${id}.activeInbound == []) (lib.attrValues ids)) "No backend may reach Grafana.";
    assert lib.assertMsg (failed gateway == []) "An ingress that imports Grafana's module must evaluate: ${lib.concatStringsSep "; " (failed gateway)}";
    assert lib.assertMsg (
      let
        host = hostOf gateway "${grafanaId}-grafana";
      in
        host.domains
        == ["grafana.example.test"]
        && (lib.head host.routes).direct_response.status == 404
        && (lib.elemAt host.routes 1).route.upgrade_configs == [{upgrade_type = "websocket";}]
        && gateway.idr.envoy.meshClusters."${grafanaId}-grafana"
        == {
          peer = grafanaId;
          port = 3000;
        }
    ) "The ingress must serve Grafana at root_url's host, without its metrics.";
    assert lib.assertMsg (!(has "serve_from_sub_path")) "At the root, Grafana must keep its default.";
    # Below a path: Grafana serves from it, and the ingress passes on only
    # what is below it, before the shared host's own routes.
    assert lib.assertMsg (failed subPath == [] && failed subPathGateway == []) "Grafana below a path must evaluate: ${lib.concatStringsSep "; " (failed subPath ++ failed subPathGateway)}";
    assert lib.assertMsg (lib.hasInfix "root_url = https://example.test/grafana\nserve_from_sub_path = true\n" subPathIni) "Below a path, Grafana must serve from it:\n${subPathIni}";
    assert lib.assertMsg (subPath.idr.mesh.healthChecks.ready.http.path
      == "/grafana/api/health"
      && lib.hasSuffix " http://127.0.0.1:3000/grafana/api/health" (lib.head subPathMachine.systemd.services.grafana.serviceConfig.ExecStartPost)
      && subPath.idr.telemetry.metrics.grafana.tcp.path == "/grafana/metrics") "Below a path, Grafana's checks and metrics must be below it.";
    assert lib.assertMsg (
      let
        host = hostOf subPathGateway "apps";
      in
        host.domains
        == ["example.test"]
        && map (route: route.match) host.routes
        == [
          {path_separated_prefix = "/grafana/metrics";}
          {prefix = "/grafana/api/live/";}
          {path_separated_prefix = "/grafana";}
          {prefix = "/";}
        ]
        && (lib.head host.routes).direct_response.status == 404
        && (lib.elemAt host.routes 1).route.upgrade_configs == [{upgrade_type = "websocket";}]
        && (lib.elemAt host.routes 2).route.cluster == "${grafanaId}-grafana"
    ) "The ingress must pass on only the path of root_url, before the shared host's routes.";
    assert lib.assertMsg (!(service.idr.mesh.peers ? ${grafanaId}) && !service.idr.mesh.rolling.enable && !(has "ha_peers")) "A single instance must keep its existing defaults.";
    assert lib.assertMsg (failed replica == [] && failed replicaGateway == []) "A replica and its ingress must evaluate: ${lib.concatStringsSep "; " (failed replica ++ failed replicaGateway)}";
    assert lib.assertMsg (lib.all (line: lib.hasInfix line replicaIni) [
      "high_availability = true\n"
      "type = postgres\n"
      "host = localhost:5432\n"
      "ssl_mode = disable\n"
      "ha_listen_address = [$__env{IDR_GRAFANA_MESH_ADDRESS}]:9094\n"
      "ha_peers = ${grafanaId}.mesh:9094\n"
    ]) "Replicas must use a shared database and their own mesh addresses for gossip.";
    assert lib.assertMsg (builtins.match ".*\npassword = \\$__file\\{${credentials}/grafana-[0-9a-f]{16}}\n.*" replicaIni != null && !(lib.hasInfix (marker "database-password") replicaIni)) "Grafana must read the database password from a credential.";
    assert lib.assertMsg (
      replica.idr.mesh.peers.${grafanaId}.activeInbound
      == gossipPorts 9094
      && lib.elem replica.idr.mesh.peers.${grafanaId}.psk replica.idr.secrets-used
      && replica.idr.mesh.rolling.enable
      && !replicaMachine.systemd.services.grafana.stopIfChanged
      && lib.elem "AF_NETLINK" replicaMachine.systemd.services.grafana.serviceConfig.RestrictAddressFamilies
      && replica.idr.mesh.healthChecks.ready.http.path == "/grafana/api/health"
    ) "Replicas must allow TCP and UDP gossip from their own service and restart in turns.";
    assert lib.assertMsg (replicaDatasources.prune && lib.all (entry: !(entry ? version)) replicaDatasources.datasources) "The provisioner versions and prunes the data sources of its declaration.";
    assert lib.assertMsg (
      let
        cluster = lib.findFirst (cluster: cluster.name == "${grafanaId}-grafana") {} replicaGateway.idr.envoy.resources.clusters;
      in
        cluster.type
        == "EDS"
        && (lib.head cluster.health_checks).http_health_check.path == "/grafana/api/health"
        && lib.all (route: route.route.retry_policy.retry_on == "connect-failure") (lib.tail (hostOf replicaGateway "${grafanaId}-grafana").routes)
    ) "The ingress must health-check the discovered replicas under their serving path, and try another when one has gone.";
    assert lib.assertMsg (failed replicaViaUrl == [] && lib.hasInfix "type = postgres\n" replicaViaUrlIni && lib.hasInfix "ha_peers = ${grafanaId}.mesh:19094\n" replicaViaUrlIni && replicaViaUrl.idr.mesh.peers.${grafanaId}.activeInbound == gossipPorts 19094) "The database URL and an override of the gossip port must flow into the defaults.";
    assert lib.assertMsg (failed replicaWithoutAlerting == [] && replicaWithoutAlerting.idr.mesh.peers.${grafanaId}.activeInbound == []) "Disabling unified alerting must leave the gossip ports closed.";
    assert lib.assertMsg (refusesReplica "requires a shared PostgreSQL or MySQL database" {} && refusesReplica "requires a shared PostgreSQL or MySQL database" {idr.grafana.settings.database.type = "sqlite3";}) "The implicit and explicit SQLite database must fail evaluation for replicas.";
    assert lib.assertMsg (refusesReplica "requires a shared PostgreSQL or MySQL database" {
      idr.grafana.settings.database = {
        type = "postgres";
        url = "sqlite3:///grafana.db";
      };
    }) "A SQLite URL overrides the database type and must fail evaluation.";
    assert lib.assertMsg (refusesReplica "requires a shared PostgreSQL or MySQL database" {
      idr.grafana.settings.database = {
        type = "postgres";
        url = "$__env{DATABASE_URL}";
      };
    }) "A replica's database URL must declare its scheme or be available as a credential.";
    assert lib.assertMsg (
      failed replicaViaCredential
      == []
      && lib.any (lib.hasInfix "grafana-database-url postgres grafana-") credentialUrlMachine.systemd.services.grafana.serviceConfig.ExecStartPre
      && lib.hasInfix "url = $__file{${credentials}/grafana-" (builtins.readFile (lib.last replicaViaCredential.process.argv))
    ) "Grafana must check the database type of a URL provided as a credential.";
    assert lib.assertMsg (refusesReplica "requires database.high_availability" {
      idr.grafana.settings.database = {
        type = "postgres";
        high_availability = false;
      };
    }) "A single-instance database setting must fail evaluation for replicas.";
    assert lib.assertMsg (refusesReplica "requires unified_alerting.ha_peers and an explicit gossip port" {idr.grafana.settings.unified_alerting.ha_listen_address = "[::]:3000";} && refusesReplica "requires unified_alerting.ha_peers and an explicit gossip port" {idr.grafana.settings.unified_alerting.ha_peers = "";}) "The HTTP port cannot carry gossip, and enabled gossip requires peers.";
    assert lib.assertMsg (failed (replicaWith {
        idr.grafana = {
          settings.database.type = "postgres";
          datasources.loki.settings.correlations = [{targetUID = "tempo";}];
        };
      })
      == []) "Replicas take correlations through the provisioner.";
    # The backend's side.
    assert lib.assertMsg (failed loki.system.services.logs
      == []
      && loki.system.services.logs.idr.mesh.peers.${grafanaId}.activeInbound
      == [
        {
          proto = "tcp";
          port = 3100;
        }
      ]) "A backend that imports a data source's module must open its port to Grafana.";
    assert lib.assertMsg (refusesBackend "idr.loki.port of the service bbbbbbbbbbbb that imports its module is 3101" {logs = backend "loki" ids.loki {idr.loki.port = 3101;};}) "A backend on another port must fail evaluation.";
    assert lib.assertMsg (refusesBackend "imports the idr.grafana.datasources.loki.module" {logs = backend "loki" ids.mimir {};}) "Another service importing the module must fail evaluation.";
    # Query gateways that ask for the data sources' passwords.
    assert lib.assertMsg (lib.concatMap failed [guardedGrafana guardedServices.logs logsGateway guardedServices.alerts alertsGateway] == []) "Data sources with passwords and their gateways must evaluate: ${lib.concatStringsSep "; " (lib.concatMap failed [guardedGrafana guardedServices.logs logsGateway guardedServices.alerts alertsGateway])}";
    assert lib.assertMsg ((guardedEntry "loki").url
      == "http://${queryIds.loki}.mesh:3100"
      && (guardedEntry "alertmanager").url == "http://${queryIds.alertmanager}.mesh:9093"
      && lib.all (kind: let
        entry = guardedEntry kind;
      in
        entry.basicAuth
        && entry.jsonData.timeout == 30
        && entry.basicAuthUser.path == "/run/idr-secrets/grafana-datasource-${kind}-user"
        && entry.basicAuthUser.source.secrets.PASSWORD.path == entry.secureJsonData.basicAuthPassword.path
        && entry.secureJsonData.basicAuthPassword.path == guardedGrafana.idr.grafana.datasources.${kind}.password.path) (lib.attrNames ids)
      && lib.length guardedGrafana.idr.secrets-used == 14) "A data source with a password must send it to its gateway, under the user name derived from it, and take its other settings.";
    assert lib.assertMsg (lib.all (id: guardedGrafana.idr.mesh.peers ? ${id}) (lib.attrValues queryIds) && !(lib.any (id: guardedGrafana.idr.mesh.peers ? ${id}) (lib.attrValues ids))) "Grafana must peer with the gateways alone.";
    assert lib.assertMsg (
      let
        table = tableOf logsGateway "query-3100";
        filters = filtersOf logsGateway "query-3100";
        users = logsGateway.idr.secrets.users-3100;
      in
        map (filter: filter.name) filters
        == [basicAuth router]
        && (lib.head filters).typed_config.users.path == users.path
        && lib.attrNames users.source.secrets == ["PASSWORD_0"]
        && lib.elem users.path (map (secret: secret.path) logsGateway.idr.secrets-used)
        && table.request_headers_to_remove == ["authorization"]
        && (lib.head table.request_headers_to_add).header.value == "main"
        && lib.all (route: (lib.last route.match.headers).string_match.exact == "main") (lib.head table.virtual_hosts).routes
        && logsGateway.idr.mesh.peers.${grafanaId}.activeInbound
        == [
          {
            proto = "tcp";
            port = 3100;
          }
        ]
        && !(guardedServices.logs.idr.mesh.peers ? ${grafanaId})
    ) "A gateway must ask for the password, keep it from the store, and keep the tenant's check.";
    assert lib.assertMsg (
      let
        table = tableOf alertsGateway "query-9093";
      in
        allowedBy table
        == [
          "DELETE /api/v2/silence/[0-9a-f-]+"
          "GET /api/v2/alerts"
          "GET /api/v2/alerts/groups"
          "GET /api/v2/receivers"
          "GET /api/v2/silence/[0-9a-f-]+"
          "GET /api/v2/silences"
          "GET /api/v2/status"
          "POST /api/v2/silences"
        ]
        && lib.all (route: lib.length route.match.headers == 1) (lib.head table.virtual_hosts).routes
        && !(table ? request_headers_to_add)
        && table.request_headers_to_remove == ["x-scope-orgid" "authorization"]
        && map (filter: filter.name) (filtersOf alertsGateway "query-9093") == [basicAuth router]
        && guardedServices.alerts.idr.alertmanager.queryGateway.id == queryIds.alertmanager
        && !(guardedServices.alerts.idr.mesh.peers ? ${grafanaId})
    ) "Alertmanager's gateway must pass what the data source reads and silences, without a tenant.";
    assert lib.assertMsg (
      let
        gateway = open.logs.services.query-gateway;
        table = tableOf gateway "query-3100";
      in
        lib.concatMap failed [open.grafana open.logs gateway]
        == []
        && map (filter: filter.name) (filtersOf gateway "query-3100") == [router]
        && !(table ? request_headers_to_remove)
        && !(gateway.idr.secrets ? users-3100)
        && !(open.grafana.idr.grafana.datasources.loki.settings ? basicAuth)
    ) "For one organization, a gateway without a password must ask for none.";
    assert lib.assertMsg (refuses "a queryGateway and a password" {idr.grafana.provisioning.organizations = ["second"];}
      && refuses "Give the data sources loki of" {
        imports = [guarded];
        idr.grafana.datasources.loki.password = lib.mkForce null;
      }) "Several organizations must fail evaluation unless every data source's gateway asks for a password.";
    assert lib.assertMsg (lib.all (extra: refuses "the passwords of the data sources loki are for their query gateways alone" {imports = [guarded extra];}) [
      {idr.grafana.datasources.loki.settings.url = "http://elsewhere.example:3100";}
      {idr.grafana.datasources.loki.settings.orgId = 2;}
      {idr.grafana.datasources.loki.settings.editable = true;}
      {idr.grafana.datasources.loki.settings.access = "direct";}
      {idr.grafana.datasources.loki.settings.uid = lib.mkForce "elsewhere";}
      {idr.grafana.datasources.loki.settings.type = lib.mkForce "prometheus";}
      {idr.grafana.datasources.loki.settings.basicAuthUser = lib.mkForce "admin";}
      {
        idr.grafana.provision.datasources.datasources = [
          {
            uid = "loki";
            basicAuth = lib.mkForce false;
          }
        ];
      }
      ({config, ...}: {
        idr.grafana.provision.datasources.datasources = [
          {
            uid = "loki";
            secureJsonData.basicAuthPassword = lib.mkForce config.idr.secrets.basic-auth;
          }
        ];
      })
    ]) "The entry of a data source with a password must keep its address, organization, plugin and authentication.";
    assert lib.assertMsg (refuses "A password requires a gateway" {idr.grafana.datasources.loki.password = source "query-password";}) "Grafana must reject a password without a gateway even when the backend is on another machine.";
    assert lib.assertMsg (refusesStore "for a password, or none" (second {queryGateway = queryIds.loki;}) ["logs-second"]) "A port of data sources with and without a password must fail evaluation.";
    assert lib.assertMsg (refusesStore "must reach idr.loki only through its query gateway" (second {}) ["logs-second"]) "A direct data source beside a gateway must fail evaluation.";
    # Mistakes that evaluation refuses.
    assert lib.assertMsg (refuses "must be a secret reference" {idr.grafana.settings.security.secret_key = lib.mkForce "plain";}) "A secret_key as text must fail evaluation.";
    assert lib.assertMsg (refuses "give settings.rendering.renderer_token as secret references" {idr.grafana.settings.rendering.renderer_token = "plain";}) "The renderer token also signs render sessions.";
    assert lib.assertMsg (refuses "give settings.database.password, secureJsonData.basicAuthPassword of data source loki as secret references" {
      idr.grafana.settings.database.password = "x";
      idr.grafana.datasources.loki.settings.secureJsonData.basicAuthPassword = "x";
    }) "A secret as text must fail evaluation.";
    assert lib.assertMsg (refuses "embeds a password" {
        idr.grafana.settings.database.url = "postgres://grafana:public-test-password@localhost:5432/grafana";
      }
      && refuses "embeds a password" {
        idr.grafana.settings.database.connection_string = "user=grafana password='public-test-password'";
      }) "Connection parameters must not expose literal passwords.";
    assert lib.assertMsg (refuses "no admin with the password" {idr.grafana.settings."auth.generic_oauth".enabled = lib.mkForce false;}) "An admin without a password must fail evaluation.";
    assert lib.assertMsg (refuses "set whitelist" {idr.grafana.settings."auth.proxy".enabled = "TRUE";}
      && refuses "set whitelist" {
        idr.grafana.settings."auth.proxy" = {
          enabled = true;
          whitelist = " ";
        };
      }) "An auth proxy without an effective whitelist must fail evaluation for every enabled spelling.";
    assert lib.assertMsg (refuses "sets server.http_port" {idr.grafana.settings.server.http_port = 3001;}) "An owned setting must fail evaluation.";
    assert lib.assertMsg (refuses "cannot hold a line break" {idr.grafana.settings.users.login_hint = lib.mkForce "two\nlines";}) "A line break must fail evaluation.";
    assert lib.assertMsg (refuses "unlike a.b" {
      idr.grafana.datasources."a.b" = {
        kind = "loki";
        id = ids.loki;
        inherit psk;
      };
    }) "A name that is no uid must fail evaluation.";
    assert lib.assertMsg (refuses "refer to elsewhere" {idr.grafana.datasources.loki.settings.jsonData.derivedFields = [{datasourceUid = "elsewhere";}];}) "A link to an unknown data source must fail evaluation.";
    assert lib.assertMsg (refuses "these inputs offer no data source: node.inputs.logs" {idr.grafana.dashboards.node.inputs.logs.datasources = lib.mkForce [];}) "A required input without a data source must fail evaluation.";
    assert lib.assertMsg (refuses "offers data sources of one type: node.inputs.logs" {idr.grafana.dashboards.node.inputs.logs.datasources = lib.mkForce ["loki" "mimir"];}) "An input of data sources of several types must fail evaluation.";
    assert lib.assertMsg (refuses "that Grafana does not provision: overview.inputs.metrics: nowhere" {idr.grafana.dashboards.overview.inputs.metrics.datasources = lib.mkForce ["nowhere"];}) "An input of an unknown data source must fail evaluation.";
    assert lib.assertMsg (refuses "node name a folder that is not declared" {idr.grafana.dashboards.node.folder = lib.mkForce "elsewhere";} && refuses "fleet, mesh have a parent that is unknown or contains them" {idr.grafana.folders.fleet.parent = "mesh";}) "A dashboard or folder in an unknown folder, or folders in a cycle, must fail evaluation.";
    assert lib.assertMsg (refuses "the uids of folders and dashboards" {
      idr.grafana.dashboards."a.b" = {
        file = dashboard;
        inputs.DS_METRICS.datasources = ["mimir"];
      };
    }) "A dashboard whose name is no uid must fail evaluation.";
    assert lib.assertMsg (refuses "redacted receiver settings" ({config, ...}: {
        idr.grafana.provision.alerting.templates = lib.mkForce [
          {
            name = "public";
            template = config.idr.secrets.hook-password;
          }
        ];
      })
      && refuses "plugin secureJsonData" ({config, ...}: {
        idr.grafana.provision.plugins.apps = [
          {
            type = "some-app";
            jsonData.password = config.idr.secrets.hook-password;
          }
        ];
      })) "Secret references in public provisioning fields must fail evaluation.";
    assert lib.assertMsg (refuses "deleteRules are not taken" {
        idr.grafana.provision.alerting.deleteRules = [
          {
            orgId = 1;
            uid = "rule";
          }
        ];
      }
      && refuses "in the organization 1 only" {
        idr.grafana.provision.plugins.apps = [
          {
            type = "some-app";
            org_id = 2;
          }
        ];
      }) "Removals by file and other organizations must fail evaluation.";
    assert lib.assertMsg (refuses "idr takes Grafana's JWT sign-in" {idr.grafana.settings."auth.jwt".url_login = true;} && refuses "which loki set" {idr.grafana.datasources.loki.settings.version = 3;}) "The provisioner's sign-in and the data sources' versions must be idr's.";
    assert lib.assertMsg (refuses "must be an HTTPS URL" {idr.grafana.settings.server.root_url = lib.mkForce "http://grafana.example.test/";}) "An ingress without an HTTPS root_url must fail evaluation.";
    assert lib.assertMsg (refuses "must be an HTTPS URL" {idr.grafana.settings.server.root_url = lib.mkForce "https://example.test/grafana//";}) "A path with an empty segment must fail evaluation.";
    assert lib.assertMsg (refuses "only with server.serve_from_sub_path" {
      idr.grafana.settings.server.root_url = lib.mkForce "https://example.test/grafana/";
      idr.grafana.settings.server.serve_from_sub_path = false;
    }) "An ingress to a path that Grafana does not serve from must fail evaluation.";
    assert lib.assertMsg (refuses "requires a path" {idr.grafana.virtualHost = "apps";}) "A shared host without a path must fail evaluation.";
    # The alerts on Grafana's own metrics, beside those on its provisioner.
    assert lib.assertMsg (lib.all (alerts: alerts ? grafana-provision && !(alerts ? idr-grafana)) [service.idr.telemetry.alerts alertGroups.unmeasured]) "Without a collector or Grafana's metrics, only the provisioner must have alerts.";
    assert lib.assertMsg (lib.all (source: alertGroups.${source} ? grafana-provision && alertGroups.${source} ? idr-grafana) ["grafana" "adjusted"]) "Grafana and its provisioner must both have alerts.";
    assert promql.tested "grafana" monitored.system.services.grafana {inherit (alertGroups.grafana) idr-grafana;};
    assert lib.assertMsg ((alertRules "adjusted").IdrGrafanaRequestsFailing.for == "1800s" && lib.attrNames (alertRules "adjusted") == lib.remove "IdrGrafanaDashboardsSlow" (lib.attrNames (alertRules "grafana"))) "An operator's definitions must replace the defaults.";
      pkgs.runCommand "grafana-evaluation" {nativeBuildInputs = [pkgs.jq];} ''
        # The resources as the provisioner applies them, which Grafana took
        # when the bundle was built.
        cmp ${service.idr.mesh.declarations.provisioning.file} ${otherReplica.idr.mesh.declarations.provisioning.file}
        bundle=${service.idr.grafana.provisioning.bundle}
        jq --exit-status '.manager == "provisioned" and ([.folders[].uid] == ["provisioned", "fleet", "mesh"]) and ([.folders[].permissions] == [[], [], [{role: "Viewer", permission: 1}]])' $bundle
        jq --exit-status '.dashboards[] | select(.uid == "node") | .apiVersion == "dashboard.grafana.app/v1" and .folder == "fleet" and .spec.uid == null and .spec.id == null and .spec.__inputs == [] and ([.spec.templating.list[] | [.name, .hide, .regex]] == [["DS_METRICS", 2, "/^(mimir)$/"], ["logs", 0, "/^(loki|Archive)$/"]]) and .spec.templating.list[1].label == "Logs" and .spec.templating.list[1].current.value == "loki"' $bundle
        jq --exit-status '.dashboards[] | select(.uid == "overview") | .apiVersion == "dashboard.grafana.app/v2beta1" and .folder == null and ([.spec.variables[] | [.kind, .spec.name, .spec.hide]] == [["DatasourceVariable", "metrics", "hideVariable"], ["ConstantVariable", "source", "hideVariable"]]) and .spec.variables[0].spec.pluginId == "prometheus" and .spec.variables[1].spec.query == "host"' $bundle
        jq --exit-status '(.contactPoints[0].settings.password | keys) == ["__idr_secret"] and .templates[0].name == "summary" and .ruleGroups[0].folderUid == "fleet" and .ruleGroups[0].body.interval == 60 and .ruleGroups[0].body.rules[0].ruleGroup == "nodes" and .correlations[0].sourceUID == "loki" and .correlations[0].body.config.target.query == "''${__value.raw}"' $bundle
        jq --exit-status '.ruleGroups[0].body.rules[1] | .record == {metric: "node_load:record", from: "A", target_datasource_uid: "mimir"} and ([has("condition", "noDataState", "execErrState")] | any | not)' $bundle
        ! grep --quiet never-in-the-store $bundle
        grep --quiet "Grafana does not redact username" ${publicReceiverSecret}/testBuildFailure.log
        grep --quiet "Grafana refuses the declared resources" ${refusedResources}/testBuildFailure.log
        # Grafana starts with the example's configuration.
        test -s ${service.configData."grafana.ini".source}
        test -s ${replica.configData."grafana.ini".source}
        test -s ${replicaViaCredential.configData."grafana.ini".source}
        grep --quiet "has no plugin for the data sources clickhouse of type grafana-clickhouse-datasource" ${refused}/testBuildFailure.log
        # promtool passed the tests of the alerts.
        test -e ${promql.verification monitored}
        touch "$out"
      '';
  };
}
