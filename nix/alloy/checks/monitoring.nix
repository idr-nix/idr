# The whole monitoring path on the mesh fixture: beta collects the journal,
# that of a NixOS container, the metrics, traces and logs that three workloads serve, push or write to a
# file, the spans of an Envoy, those and the metrics that Beyla records of it, and eBPF profiles, and
# routes them to alpha's Loki, Mimir, Tempo and Pyroscope through their gateways, which take nothing
# else from it. The
# test reads the data through Grafana's provisioned data sources. A rule
# that a workload declares reaches Mimir's ruler and the Alertmanager.
top: {lib, ...}: {
  perSystem = {pkgs, ...}: {
    checks.monitoring = pkgs.testers.runNixOSTest ({
      config,
      meshFixture,
      ...
    }: let
      nodePkgs = config.node.pkgs;
      busybox = lib.getExe nodePkgs.busybox;
      key = {exec = "printf %s ${meshFixture.psk}";};
      password = uid: {template = "public-test-${uid}";};
      ids = {
        alloy = "a11000000001";
        workload-1 = "100000000001";
        workload-2 = "100000000002";
        workload-3 = "100000000003";
        front = "100000000004";
        loki = "300000000001";
        mimir = "300000000002";
        tempo = "300000000003";
        pyroscope = "300000000004";
        grafana = "300000000005";
        alertmanager = "300000000006";
        loki-gateway = "300000000011";
        mimir-gateway = "300000000012";
        tempo-gateway = "300000000013";
        pyroscope-gateway = "300000000014";
        loki-query-gateway = "300000000021";
        mimir-query-gateway = "300000000022";
        tempo-query-gateway = "300000000023";
        pyroscope-query-gateway = "300000000024";
        alertmanager-query-gateway = "300000000025";
      };
      collector = config.nodes.beta.system.services.alloy.idr.alloy.sinks;
      betaPassword = config.nodes.alpha.system.services.grafana.idr.secrets.logs-beta;
      # A workload of the mesh that serves a page; workload-1 also serves
      # metrics, pushes with OTLP and declares an alert that always fires.
      workload = name: extra:
        lib.recursiveUpdate {
          imports = [top.self.modules.service.mesh];
          idr.mesh.id = ids.${name};
          process.argv = [busybox "httpd" "-f" "-p" "127.0.0.1:9100" "-h" (nodePkgs.writeTextDir "metrics.txt" "check_requests_total{path=\"/\"} 7\n")];
          systemd.service.serviceConfig.DynamicUser = true;
        }
        extra;
      # An Envoy outside every source that Beyla's selector matches too, and
      # that claims to be front's.
      envoy = lib.getExe config.nodes.beta.system.services.front.idr.envoy.package;
      impostor = nodePkgs.writeText "impostor.json" (builtins.toJSON {
        static_resources.listeners = [
          {
            name = "impostor";
            address.socket_address = {
              address = "127.0.0.1";
              port_value = 9200;
            };
            filter_chains = [
              {
                filters = [
                  {
                    name = "envoy.filters.network.http_connection_manager";
                    typed_config = {
                      "@type" = "type.googleapis.com/envoy.extensions.filters.network.http_connection_manager.v3.HttpConnectionManager";
                      stat_prefix = "impostor";
                      route_config.virtual_hosts = [
                        {
                          name = "all";
                          domains = ["*"];
                          routes = [
                            {
                              match.prefix = "/";
                              direct_response.status = 204;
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
          }
        ];
      });
    in {
      imports = [(lib.modules.importApply ../../mesh/checks/fixture.nix {inherit top;})];
      name = "monitoring";
      nodes.beta = {
        imports = [
          top.self.modules.nixos.telemetry
          top.self.modules.nixos.alloy
          (import ../../preset/base/nixos-containers.nix top)
        ];
        # Declared by the rest of the base preset, which the fixture lacks.
        options.idr.preset.base.enable = lib.mkOption {default = true;};
        config.containers.probe.config = {};
        config.virtualisation.memorySize = lib.mkForce 2048;
        config.virtualisation.emptyDiskImages = [128 128 16];
        config.networking.hostId = "33333333";
        config.boot.supportedFilesystems = ["zfs"];
        config.system.services = {
          alloy = {
            imports = [top.self.modules.service.alloy];
            idr.mesh.id = ids.alloy;
            idr.alloy = {
              sinks = {
                loki-alpha = {
                  kind = "loki";
                  id = ids.loki-gateway;
                  psk = key;
                  tenant = "alpha";
                };
                loki-beta = {
                  kind = "loki";
                  id = ids.loki-gateway;
                  psk = key;
                  tenant = "beta";
                  # The gateway takes each tenant on a port of its own.
                  port = 3102;
                };
                metrics = {
                  kind = "mimir";
                  id = ids.mimir-gateway;
                  psk = key;
                };
                traces = {
                  kind = "tempo";
                  id = ids.tempo-gateway;
                  psk = key;
                };
                profiles = {
                  kind = "pyroscope";
                  id = ids.pyroscope-gateway;
                  psk = key;
                };
              };
              routes = [
                {
                  from = ["workload-1" "workload-2"];
                  signals = ["logs"];
                  to = ["loki-alpha"];
                }
                {
                  from = ["workload-1" "workload-3"];
                  signals = ["logs"];
                  to = ["loki-beta"];
                }
                {
                  from = ["container-probe"];
                  signals = ["logs"];
                  to = ["loki-beta"];
                }
                {
                  from = ["host" "kernel" "audit" "unattributed"];
                  signals = ["logs"];
                  to = ["loki-alpha"];
                }
                {
                  signals = ["metrics" "traces" "profiles"];
                  to = ["metrics" "traces" "profiles"];
                }
              ];
            };
          };
          workload-1 = workload "workload-1" {
            idr.telemetry = {
              journal.stages = [
                {
                  "stage.replace" = {
                    expression = "both=(\\S+)";
                    replace = "redacted";
                  };
                }
              ];
              metrics.app = {
                format = "prometheus";
                tcp = {
                  port = 9100;
                  path = "/metrics.txt";
                  interval = "5s";
                };
              };
              traces.spans = {};
              logs.events = {};
              alerts.check = {
                interval = "10s";
                rules.MonitoringCheckFiring = {
                  expr = "vector(1)";
                  labels.severity = "none";
                };
              };
              # A dashboard whose logs reach two tenants.
              dashboards.overview = {
                file = builtins.toFile "overview.json" (builtins.toJSON {
                  title = "Workload";
                  panels = [
                    {
                      title = "Requests";
                      datasource.uid = "\${metrics}";
                    }
                    {
                      title = "Journal";
                      datasource.uid = "\${logs}";
                    }
                  ];
                });
                inputs = {
                  metrics.signal = "metrics";
                  logs.signal = "logs";
                };
              };
            };
          };
          workload-2 = workload "workload-2" {
            systemd.service.serviceConfig.StateDirectory = "workload-2";
            idr.telemetry = {
              logs.access = {
                format = "text";
                file = "/var/lib/workload-2/access.log";
              };
              journal.stages = [
                {
                  "stage.replace" = {
                    expression = "token=(\\S+)";
                    replace = "redacted";
                  };
                }
                {
                  "stage.match" = {
                    selector = "{source=\"workload-2\"} |= \"stage-noise\"";
                    action = "drop";
                  };
                }
              ];
            };
          };
          workload-3 = workload "workload-3" {};
          # An Envoy that traces the requests it forwards, as its guide shows,
          # to a listener of its own that answers with the traceparent that
          # it received.
          front = {config, ...}: let
            typed = type: {"@type" = "type.googleapis.com/envoy.${type}";};
            router = {
              name = "envoy.filters.http.router";
              typed_config = typed "extensions.filters.http.router.v3.Router";
            };
            manager = settings: {
              name = "envoy.filters.network.http_connection_manager";
              typed_config =
                typed "extensions.filters.network.http_connection_manager.v3.HttpConnectionManager"
                // {http_filters = [router];}
                // settings;
            };
            cluster = name: port: options:
              {
                inherit name;
                type = "STATIC";
                load_assignment = {
                  cluster_name = name;
                  endpoints = [
                    {
                      lb_endpoints = [
                        {
                          endpoint.address.socket_address = {
                            address = "127.0.0.1";
                            port_value = port;
                          };
                        }
                      ];
                    }
                  ];
                };
              }
              // options;
          in {
            imports = [top.self.modules.service.envoy];
            idr.mesh.id = ids.front;
            idr.envoy.httpRedirect.enable = false;
            idr.telemetry.traces.requests = {};
            # Beyla traces and measures the requests that it serves too.
            idr.telemetry.beyla = {
              enable = true;
              instrument = [{exe_path = "*/bin/envoy";}];
            };
            idr.envoy.resources = {
              listeners = [
                {
                  name = "http";
                  address.socket_address = {
                    address = "127.0.0.1";
                    port_value = 8000;
                  };
                  filter_chains = [
                    {
                      filters = [
                        (manager {
                          stat_prefix = "http";
                          route_config.virtual_hosts = [
                            {
                              name = "all";
                              domains = ["*"];
                              routes = [
                                {
                                  match.prefix = "/";
                                  route.cluster = "echo";
                                }
                              ];
                            }
                          ];
                          tracing.provider = {
                            name = "envoy.tracers.opentelemetry";
                            typed_config =
                              typed "config.trace.v3.OpenTelemetryConfig"
                              // {
                                grpc_service.envoy_grpc.cluster_name = "telemetry";
                                service_name = "front";
                              };
                          };
                        })
                      ];
                    }
                  ];
                }
                {
                  name = "echo";
                  address.socket_address = {
                    address = "127.0.0.1";
                    port_value = 8001;
                  };
                  filter_chains = [
                    {
                      filters = [
                        (manager {
                          stat_prefix = "echo";
                          route_config.virtual_hosts = [
                            {
                              name = "all";
                              domains = ["*"];
                              routes = [
                                {
                                  match.prefix = "/";
                                  direct_response.status = 204;
                                  response_headers_to_add = [
                                    {
                                      header = {
                                        key = "x-traceparent";
                                        value = "%REQ(traceparent)%";
                                      };
                                    }
                                  ];
                                }
                              ];
                            }
                          ];
                        })
                      ];
                    }
                  ];
                }
              ];
              clusters = [
                (cluster "echo" 8001 {})
                (cluster "telemetry" config.idr.telemetry.otlp.grpcPort {
                  typed_extension_protocol_options."envoy.extensions.upstreams.http.v3.HttpProtocolOptions" =
                    typed "extensions.upstreams.http.v3.HttpProtocolOptions"
                    // {explicit_http_config.http2_protocol_options = {};};
                })
              ];
            };
          };
        };
      };

      nodes.alpha = {
        config,
        nodes,
        ...
      }: let
        services = config.system.services;
        grafana = services.grafana.idr.grafana.datasources;
      in {
        imports = [top.self.modules.nixos.telemetry];
        specialisation.promoted.configuration.system.services.grafana.idr.secrets.logs-beta.sopsFile =
          ../../testing/fixtures/runtime-secrets/promoted.enc.json;
        # Forwarding every etcd connection to the emulated serial port can
        # stall this VM during boot. Keep the full journal.
        services.journald.settings.Journal.MaxLevelConsole = lib.mkForce "warning";
        virtualisation = {
          memorySize = lib.mkForce 4096;
          cores = lib.mkForce 4;
        };
        system.services = {
          loki = {
            imports = [
              top.self.modules.service.loki
              collector.loki-alpha.module
              collector.loki-beta.module
              grafana.logs-alpha.module
              grafana.logs-beta.module
            ];
            idr.mesh.id = ids.loki;
            idr.loki.gateway.id = ids.loki-gateway;
            idr.loki.settings.schema_config.configs = [
              {
                from = "2026-01-01";
                store = "tsdb";
                object_store = "filesystem";
                schema = "v13";
                index = {
                  prefix = "index_";
                  period = "24h";
                };
              }
            ];
          };
          mimir = {
            imports = [top.self.modules.service.mimir collector.metrics.module grafana.metrics.module];
            idr.mesh.id = ids.mimir;
            idr.mimir.gateway.id = ids.mimir-gateway;
            # Observe both failure and recovery within the check, even with
            # a minute between Alloy's scrapes.
            idr.mimir.settings.ruler.evaluation_interval = "10s";
            idr.mimir.settings.limits.ruler_evaluation_delay_duration = "5s";
            idr.mimir.alertmanager = {
              id = ids.alertmanager;
              psk = key;
            };
          };
          tempo = {
            imports = [top.self.modules.service.tempo collector.traces.module grafana.traces.module];
            idr.mesh.id = ids.tempo;
            idr.tempo.gateway.id = ids.tempo-gateway;
          };
          pyroscope = {
            imports = [top.self.modules.service.pyroscope collector.profiles.module grafana.profiles.module];
            idr.mesh.id = ids.pyroscope;
            idr.pyroscope.gateway.id = ids.pyroscope-gateway;
          };
          alertmanager = {
            imports = [top.self.modules.service.alertmanager services.mimir.idr.mimir.alertmanager.module grafana.alerts.module];
            idr.mesh.id = ids.alertmanager;
            idr.alertmanager.settings = {
              route.receiver = "check";
              receivers = [{name = "check";}];
            };
          };
          grafana = {config, ...}: {
            imports = [top.self.modules.service.grafana];
            idr.mesh.id = ids.grafana;
            idr.secrets = {
              secret-key.exec = "printf %s public-test-secret-key";
              admin.exec = "printf %s public-test-admin";
              logs-beta = {
                sopsFile = lib.mkDefault ../../testing/fixtures/runtime-secrets/generated.enc.json;
                format = "json";
                key = "password";
                generate.password = {};
              };
            };
            idr.grafana = {
              provisioning.organizations = ["Support"];
              inherit
                (top.idr-lib.alloy.dashboards {
                  service = "alloy";
                  datasources = {
                    logs-alpha = "loki-alpha";
                    logs-beta = "loki-beta";
                    metrics = "metrics";
                    traces = "traces";
                    profiles = "profiles";
                  };
                } {beta.config = nodes.beta;})
                dashboards
                folders
                ;
              settings.security = {
                secret_key = config.idr.secrets.secret-key;
                admin_password = config.idr.secrets.admin;
              };
              datasources = {
                logs-alpha = {
                  kind = "loki";
                  id = ids.loki;
                  queryGateway = ids.loki-query-gateway;
                  psk = key;
                  password = password "logs-alpha";
                  tenant = "alpha";
                };
                logs-beta = {
                  kind = "loki";
                  id = ids.loki;
                  queryGateway = ids.loki-query-gateway;
                  psk = key;
                  password = config.idr.secrets.logs-beta;
                  tenant = "beta";
                  port = 3102;
                };
                metrics = {
                  kind = "mimir";
                  id = ids.mimir;
                  queryGateway = ids.mimir-query-gateway;
                  psk = key;
                  password = password "metrics";
                };
                traces = {
                  kind = "tempo";
                  id = ids.tempo;
                  queryGateway = ids.tempo-query-gateway;
                  psk = key;
                  password = password "traces";
                };
                profiles = {
                  kind = "pyroscope";
                  id = ids.pyroscope;
                  queryGateway = ids.pyroscope-query-gateway;
                  psk = key;
                  password = password "profiles";
                };
                alerts = {
                  kind = "alertmanager";
                  id = ids.alertmanager;
                  queryGateway = ids.alertmanager-query-gateway;
                  psk = key;
                  password = password "alerts";
                };
              };
            };
          };
        };
      };

      testScript =
        meshFixture.script
        + ''
          import base64
          import time
          import urllib.parse

          curl = "curl --noproxy '*' --fail --silent --show-error --globoff --max-time 10 "
          ids = json.loads('${builtins.toJSON ids}')

          # Grafana's answer, or an exception that carries it.
          def grafana(path, data=None, method=None):
              verb = "" if method is None else f"-X {method} "
              body = "" if data is None else f"-H 'Content-Type: application/json' --data '{data}' "
              answer = alpha.succeed(inside(
                  "curl --noproxy '*' --silent --show-error --globoff --max-time 10 --write-out '\\n%{http_code}' "
                  + "-u admin:public-test-admin " + verb + body + f"'http://127.0.0.1:3000{path}'", "grafana"))
              text, _, status = answer.rpartition("\n")
              if int(status) >= 400:
                  raise Exception(f"{path}: {status} {text}")
              return json.loads(text) if text else None

          def proxy(datasource, path):
              return f"/api/datasources/proxy/uid/{datasource}{path}"

          def alerts(name):
              result = alpha.succeed(inside(curl + "http://127.0.0.1:9093/api/v2/alerts", "alertmanager"))
              return [alert for alert in json.loads(result) if alert["labels"]["alertname"] == name]

          def metrics(query):
              return grafana(proxy("metrics", "/api/v1/query?query=" + urllib.parse.quote(query)))["data"]["result"]

          # Envoy and Beyla can report the same request at different times.
          def trace_batches(trace, sdk):
              found = alpha.succeed(inside(curl + "-u admin:public-test-admin -H 'Accept: application/json' " + f"'http://127.0.0.1:3000{proxy('traces', '/api/traces/' + trace)}'", "grafana"))
              tag = {"key": "telemetry.sdk.name", "value": {"stringValue": sdk}}
              return [batch for batch in json.loads(found)["batches"] if tag in batch["resource"]["attributes"]]

          def streams(datasource, selector):
              return grafana(proxy(datasource, "/loki/api/v1/series?match[]=" + urllib.parse.quote(selector)))["data"]

          def lines(datasource, query):
              result = grafana(proxy(datasource, "/loki/api/v1/query_range?limit=100&query=" + urllib.parse.quote(query)))["data"]["result"]
              return [line for stream in result for _, line in stream["values"]]

          def eventually(what, check, timeout=120):
              deadline = time.monotonic() + timeout
              while True:
                  try:
                      value = check()
                      if value:
                          return value
                  except Exception as error:
                      value = error
                  if time.monotonic() > deadline:
                      raise Exception(f"{what}: {value}")
                  time.sleep(2)

          # Any answer would give curl another status than these, which it has
          # for a name without an address, a refused connection and a timeout,
          # and a timeout of an answer comes after a connection.
          def unreachable(machine, unit, url):
              status, connections = machine.execute(inside(curl + f"--connect-timeout 2 --output /dev/null --write-out %{{num_connects}} {url}", unit))
              assert status in (6, 7, 28) and connections.strip() == "0", f"{unit} gets status {status} from {url} after {connections} connections"

          # Runs the script as the workload that owns the log file, whom the
          # follower requires.
          def write_log(script):
              beta.succeed(
                  'nsenter --target "$(systemctl show workload-2.service --property=MainPID --value)" --mount '
                  '--setuid "$(systemctl show workload-2.service --property=UID --value)" '
                  '--setgid "$(systemctl show workload-2.service --property=GID --value)" '
                  f"sh -c 'cd /var/lib/workload-2 && {script}'"
              )

          # A line that journald attributes to the unit: it reads the unit of
          # a stream's process when the first line arrives, so the writer
          # stays a moment.
          def journal_line(unit, text):
              beta.succeed(f"sh -c 'echo $$ > /sys/fs/cgroup$(systemctl show -P ControlGroup {unit}.service)/cgroup.procs && (echo {text}; sleep 2) | systemd-cat -t check'")

          setup_mesh()
          # Leave the mirror degraded and the filesystem low on space and
          # inodes while the other checks run.
          beta.succeed(
              "zpool create testpool mirror /dev/vdb /dev/vdc",
              "echo intact > /testpool/probe",
              "zpool offline testpool /dev/vdc",
              "mkfs.ext4 -N 128 /dev/vdd",
              "mount --mkdir /dev/vdd /capacity",
          )
          available, inodes = map(int, beta.succeed("df -B1 --output=avail,iavail /capacity | tail -1").split())
          beta.succeed(
              f"fallocate -l {available * 9 // 10} /capacity/blocks",
              f"touch $(seq -f /capacity/file%g {inodes - 2})",
          )
          for unit in ["loki", "mimir", "tempo", "pyroscope", "alertmanager", "grafana", "loki-gateway", "mimir-gateway", "tempo-gateway", "pyroscope-gateway"]:
              alpha.wait_for_unit(f"{unit}.service", timeout=180)
          beta.wait_for_unit("alloy.service", timeout=180)
          for name in ["workload-1", "workload-2", "workload-3"]:
              beta.wait_for_unit(f"{name}.service")
              wait_registered(beta, name)

          # Front's Envoy, and an impostor in a unit of no source that claims
          # to be it, which Beyla finds while the other subtests run.
          beta.wait_for_unit("front.service")
          envoy_pid = beta.succeed("pgrep --parent $(systemctl show front.service --property=MainPID --value) --exact envoy").strip()
          beta.succeed(
              "systemd-run --unit=impostor --property=Environment=OTEL_SERVICE_NAME=impostor "
              + f"--property=Environment=OTEL_RESOURCE_ATTRIBUTES=service.instance.id=beta:{envoy_pid},source=front,machine=beta,unit=front.service "
              + "${envoy} --config-path ${impostor} --base-id 99"
          )

          with subtest("journal logs follow the routes, with the collector's identity"):
              for name in ["workload-1", "workload-2", "workload-3"]:
                  journal_line(name, f"hello-from-{name}")
              for datasource, expected in [("logs-alpha", ["workload-1", "workload-2"]), ("logs-beta", ["workload-1", "workload-3"])]:
                  for name in expected:
                      found = eventually(f"{name} in {datasource}", lambda: lines(datasource, f'{{source="{name}"}} |= "hello-from-{name}"'))
                      assert found, found
                  labels = eventually(f"streams of {expected[0]}", lambda: streams(datasource, f'{{source="{expected[0]}", job="journal"}}'))
                  assert all(stream["machine"] == "beta" and stream["service_name"] == expected[0] for stream in labels), labels
              assert not lines("logs-alpha", '{source="workload-3"}'), "workload-3 must not reach the tenant alpha"
              assert not lines("logs-beta", '{source="workload-2"}'), "workload-2 must not reach the tenant beta"

          with subtest("a NixOS container's journal reaches its source's route"):
              beta.wait_for_unit("container@probe.service")
              beta.succeed("nixos-container run probe -- logger -t check hello-from-probe")
              eventually("the container's line", lambda: lines("logs-beta", '{source="container-probe", job="container@probe"} |= "hello-from-probe"'))
              assert len(lines("logs-beta", '{source=~".+"} |= "hello-from-probe"')) == 1, "the line reaches the tenant beta once"
              assert not lines("logs-alpha", '{source=~".+"} |= "hello-from-probe"'), "the container must not reach the tenant alpha"

          with subtest("a log file reaches the routes of its source's journal"):
              write_log("echo from-the-file >> access.log")
              eventually("the file's line", lambda: lines("logs-alpha", '{source="workload-2"} |= "from-the-file"'))
              assert not lines("logs-beta", '{source="workload-2"}'), "workload-2 must not reach the tenant beta"

              # Each line goes out once, whatever becomes of the file.
              follower = beta.succeed("systemctl list-units --plain --no-legend 'idr-telemetry-log-workload-2-access-*' | cut -d' ' -f1").strip()
              followed = "journalctl --boot --identifier=access --output=cat --priority="
              expected = ["from-the-file"]

              def goes_out(line):
                  expected.append(line)
                  beta.wait_until_succeeds(f"{followed}info..info | grep --line-regexp {line}", timeout=10)
                  assert beta.succeed(f"{followed}info..info").splitlines() == expected

              write_log("mv access.log access.log.1 && echo renamed-away > access.log")
              goes_out("renamed-away")
              write_log("echo truncated > access.log")
              goes_out("truncated")
              beta.succeed(f"systemctl stop {follower}")
              write_log("echo while-down >> access.log")
              beta.succeed(f"systemctl start {follower}")
              goes_out("while-down")
              # A power loss takes the last lines, but not their position.
              beta.succeed(f"systemctl stop {follower}")
              write_log("truncate --size=-11 access.log")
              starts = f"{followed}notice..notice | grep --count 'following from byte'"
              started = int(beta.succeed(starts))
              beta.succeed(f"systemctl start {follower}")
              beta.wait_until_succeeds(f"test $({starts}) -gt {started}", timeout=10)
              write_log("echo after-a-loss >> access.log")
              goes_out("after-a-loss")

          with subtest("a source's stages change its own entries before the sink gets them"):
              journal_line("workload-2", "stage-noise")
              journal_line("workload-2", "login token=stage-secret-journal ok")
              journal_line("workload-1", "login token=stage-secret-other ok")
              journal_line("workload-1", "login both=stage-secret-both ok")
              write_log("echo file token=stage-secret-file >> access.log")
              for line in ["login token=redacted ok", "file token=redacted"]:
                  eventually(line, lambda: lines("logs-alpha", f'{{source="workload-2"}} |= "{line}"'))
              eventually("the other source's line", lambda: lines("logs-alpha", '{source="workload-1"} |= "token=stage-secret-other"'))
              for datasource in ["logs-alpha", "logs-beta"]:
                  eventually(f"the redacted line in {datasource}", lambda: lines(datasource, '{source="workload-1"} |= "login both=redacted ok"'))
                  assert not lines(datasource, '{source=~".+"} |~ "stage-secret-(journal|file|both)|stage-noise"'), "the stages apply before every sink"

          with subtest("a burst of short-lived senders never reaches the source host"):
              beta.succeed("sh -c 'echo $$ > /sys/fs/cgroup$(systemctl show -P ControlGroup workload-1.service)/cgroup.procs && for i in $(seq 40); do logger -t burst burst-check & done; wait'")
              eventually("the burst", lambda: lines("logs-alpha", '{source=~"workload-1|unattributed"} |= "burst-check"'))
              assert not lines("logs-alpha", '{source="host"} |= "burst-check"')

          with subtest("pushed logs keep one stream per source, whatever the sender claims"):
              now = time.time_ns()
              record = {"resourceLogs": [{"resource": {"attributes": [
                  {"key": "service.name", "value": {"stringValue": "intruder"}},
                  {"key": "service.instance.id", "value": {"stringValue": f"instance-{now}"}},
                  {"key": "source", "value": {"stringValue": "workload-2"}},
              ]}, "scopeLogs": [{"logRecords": [{"timeUnixNano": str(now), "body": {"stringValue": "pushed-check"}}]}]}]}
              beta.succeed(inside(curl + "-H 'Content-Type: application/json' --data '" + json.dumps(record) + "' http://localhost:4318/v1/logs", "workload-1"))
              eventually("the pushed line", lambda: lines("logs-alpha", '{source="workload-1"} |= "pushed-check"'))
              pushed = streams("logs-alpha", '{source="workload-1", job=""}')
              assert len(pushed) == 1 and pushed[0]["service_name"] == "workload-1", pushed

          with subtest("pulled metrics reach Mimir with the collector's identity"):
              series = eventually("the pulled metric", lambda: metrics('check_requests_total{source="workload-1"}'))
              labels = series[0]["metric"]
              assert labels["machine"] == "beta" and labels["job"] == "workload-1" and labels["endpoint"] == "app", labels
              eventually("node metrics", lambda: metrics('node_load1{source="host"}'))

          with subtest("pushed traces reach Tempo, found by ID"):
              trace = "5b8efff798038103d269b633813fc60c"
              now = time.time_ns()
              spans = {"resourceSpans": [{"resource": {"attributes": [
                  {"key": "service.name", "value": {"stringValue": "check-api"}},
                  {"key": "source", "value": {"stringValue": "workload-2"}},
              ]}, "scopeSpans": [{"spans": [{"traceId": trace, "spanId": "eee19b7ec3c1b174", "name": "check", "kind": 1,
                  "startTimeUnixNano": str(now), "endTimeUnixNano": str(now + 1000000)}]}]}]}
              beta.succeed(inside(curl + "-H 'Content-Type: application/json' --data '" + json.dumps(spans) + "' http://localhost:4318/v1/traces", "workload-1"))
              found = eventually("the trace", lambda: alpha.succeed(inside(curl + "-u admin:public-test-admin -H 'Accept: application/json' " + f"'http://127.0.0.1:3000{proxy('traces', '/api/traces/' + trace)}'", "grafana")))
              attributes = {a["key"]: list(a["value"].values())[0] for batch in json.loads(found)["batches"] for a in batch["resource"]["attributes"]}
              assert attributes["source"] == "workload-1" and attributes["machine"] == "beta" and attributes["service.name"] == "check-api", attributes

          with subtest("Envoy's span of a request joins the request's trace"):
              trace = "4bf92f3577b34da6a3ce929d0e0e4736"
              answer = beta.wait_until_succeeds(inside(curl + f"--dump-header - --output /dev/null -H 'traceparent: 00-{trace}-00f067aa0ba902b7-01' http://127.0.0.1:8000/", "front"), timeout=60)
              # The traceparent that Envoy passed on: of the trace, with its own span.
              forwarded = [line.split(":", 1)[1].strip() for line in answer.splitlines() if line.lower().startswith("x-traceparent:")]
              assert len(forwarded) == 1 and forwarded[0].startswith(f"00-{trace}-"), answer
              batches = eventually("Envoy's span", lambda: trace_batches(trace, "envoy"))
              attributes = {a["key"]: list(a["value"].values())[0] for batch in batches for a in batch["resource"]["attributes"]}
              assert attributes["source"] == "front" and attributes["machine"] == "beta" and attributes["service.name"] == "front", attributes
              # Span IDs in hexadecimal, or in base64 as OTLP's JSON has bytes.
              spans = [span for batch in batches for scope in batch.get("scopeSpans", []) for span in scope["spans"]]
              hexed = lambda value: value if len(value) == 16 else base64.b64decode(value).hex()
              assert ("00f067aa0ba902b7", forwarded[0].split("-")[2]) in [(hexed(span.get("parentSpanId", "")), hexed(span["spanId"])) for span in spans], batches

          with subtest("Beyla's spans of a source's process reach Tempo as the source's, and continue the request's trace"):
              # Beyla logs the first process for each executable, which can be
              # Envoy's validation process. Wait for the serving process's traffic.
              beta.wait_until_succeeds(inside(curl + "--output /dev/null http://127.0.0.1:8000/", "front") + " && " + inside(curl + "http://127.0.0.1:9094/metrics", "alloy") + " | grep 'http_server_request_duration_seconds_count' | grep --quiet 'server_port=\"8000\"'", timeout=120)
              # Once Beyla measures the impostor's requests, it traces them.
              forged = "1f0e1f0e1f0e1f0e1f0e1f0e1f0e1f0e"
              beta.wait_until_succeeds(curl + f"-H 'traceparent: 00-{forged}-1111111111111111-01' http://127.0.0.1:9200/ && " + inside(curl + "http://127.0.0.1:9094/metrics", "alloy") + " | grep --quiet 'service_name=\"impostor\"'", timeout=60)
              measured = int(beta.succeed("date +%s"))
              trace = "2a3b2a3b2a3b2a3b2a3b2a3b2a3b2a3b"
              beta.succeed(inside(curl + f"--output /dev/null -H 'traceparent: 00-{trace}-2222222222222222-01' http://127.0.0.1:8000/", "front"))
              batches = eventually("Beyla's spans", lambda: trace_batches(trace, "beyla"))
              attributes = {a["key"]: list(a["value"].values())[0] for batch in batches for a in batch["resource"]["attributes"]}
              assert attributes["source"] == "front" and attributes["machine"] == "beta" and attributes["service.instance.id"] == f"beta:{envoy_pid}" and attributes["host.name"] == "beta", attributes
              # Its span of the request has the request's parent.
              spans = [span for batch in batches for scope in batch.get("scopeSpans", []) for span in scope["spans"]]
              assert "2222222222222222" in [hexed(span.get("parentSpanId", "")) for span in spans if span["kind"] == "SPAN_KIND_SERVER"], spans
              # The impostor's spans, which Beyla sent before, belong to no source.
              alpha.fail(inside(curl + "-u admin:public-test-admin -H 'Accept: application/json' " + f"'http://127.0.0.1:3000{proxy('traces', '/api/traces/' + forged)}'", "grafana"))
              # The journal does not hold the prefix of Beyla's instance IDs.
              prefix = beta.succeed("sed --quiet 's/^BEYLA_HOSTNAME=//p' /run/alloy/beyla.env").strip()
              assert len(prefix) == 32, prefix
              beta.fail(f"journalctl --boot --output=cat | grep --quiet --fixed-strings {prefix}")

          with subtest("eBPF profiles reach Pyroscope, attributed to their sources"):
              def sources():
                  return grafana(proxy("profiles", "/querier.v1.QuerierService/LabelValues"), json.dumps({"name": "source", "start": int((time.time() - 3600) * 1000), "end": int((time.time() + 60) * 1000)})).get("names", [])
              eventually("the collector's profiles", lambda: "alloy" in sources(), timeout=180)

          with subtest("a source's dashboard reaches Grafana with the data sources of the tenants that get its signals"):
              dashboard = eventually("the dashboard", lambda: grafana("/api/dashboards/uid/workload-1-overview"))["dashboard"]
              variables = {variable["name"]: variable for variable in dashboard["templating"]["list"]}
              assert [variables["logs"]["regex"], variables["logs"]["hide"]] == ["/^(logs-alpha|logs-beta)$/", 0], variables
              assert [variables["metrics"]["regex"], variables["metrics"]["hide"]] == ["/^(metrics)$/", 2], variables
              assert grafana("/api/dashboards/uid/idr-mesh-workloads")["dashboard"]["title"] == "Mesh workloads"
              red = grafana("/api/dashboards/uid/front-beyla")["dashboard"]
              assert red["title"] == "Beyla requests: front", red
              variables = {variable["name"]: variable for variable in red["templating"]["list"]}
              assert variables["metrics"]["regex"] == "/^(metrics)$/", variables
              assert variables["source"]["query"] == "front", variables
              alpha.fail(inside(curl + "-u admin:public-test-admin http://127.0.0.1:3000/api/dashboards/uid/workload-1-beyla", "grafana"))

          with subtest("a workload's alert reaches the Alertmanager through Mimir's ruler"):
              eventually("the alert", lambda: alerts("MonitoringCheckFiring"), timeout=180)

          with subtest("a degraded ZFS mirror raises an alert while the data stays readable"):
              alert, = eventually("the pool alert", lambda: alerts("IdrZfsPoolUnhealthy"))
              pool = tuple(alert["labels"][key] for key in ("machine", "zpool", "state"))
              assert pool == ("beta", "testpool", "degraded"), alert
              assert all(value in alert["annotations"]["summary"] for value in pool), alert
              beta.succeed("grep -x intact /testpool/probe", "zpool online testpool /dev/vdc")

          with subtest("low space and inodes put both filesystem alerts into pending"):
              filesystem = 'machine="beta",mountpoint="/capacity",device="/dev/vdd",fstype="ext4"'
              for name in ["IdrFilesystemSpaceLow", "IdrFilesystemInodesLow"]:
                  eventually(name, lambda: metrics(f'ALERTS{{{filesystem},alertname="{name}",alertstate="pending"}}'))
              beta.succeed("rm /capacity/blocks /capacity/file*")

          with subtest("the collector reaches only the gateways' pushes, to the tenant of each port"):
              now = time.time_ns()
              push = json.dumps({"streams": [{"stream": {"source": "forced"}, "values": [[str(now), "forced-tenant-check"]]}]})
              gateway = f"http://{ids['loki-gateway']}.mesh"
              beta.succeed(inside(curl + f"-H 'Content-Type: application/json' -H 'X-Scope-OrgID: alpha' --data '{push}' {gateway}:3100/loki/api/v1/push", "alloy"))
              eventually("the pushed line", lambda: lines("logs-alpha", '{source="forced"} |= "forced-tenant-check"'))
              assert not lines("logs-beta", '{source="forced"}'), "the gateway sets the tenant of its port"
              def status(method, url, options=""):
                  return beta.succeed(inside(f"curl --noproxy '*' --silent --globoff --max-time 10 --output /dev/null --write-out '%{{http_code}}' {options} -X {method} '{url}'", "alloy")).strip()
              assert status("POST", f"{gateway}:3100/loki/api/v1/push", "-H 'X-Scope-OrgID: beta'") == "503"
              for method, url, options in [
                  ("GET", f"{gateway}:3100/loki/api/v1/query_range?query=%7Bsource%3D%22forced%22%7D", ""),
                  ("GET", f"{gateway}:3102/loki/api/v1/labels", ""),
                  ("GET", f"{gateway}:3100/loki/api/v1/push", ""),
                  ("GET", f"{gateway}:3100/config", ""),
                  ("GET", f"http://{ids['mimir-gateway']}.mesh:8080/prometheus/api/v1/query?query=up", ""),
                  ("GET", f"http://{ids['mimir-gateway']}.mesh:8080/config", ""),
                  ("POST", f"http://{ids['pyroscope-gateway']}.mesh:4040/querier.v1.QuerierService/LabelNames", "-H 'Content-Type: application/json' --data '{}'"),
                  ("GET", f"http://{ids['tempo-gateway']}.mesh:4317/api/search", "--http2-prior-knowledge"),
              ]:
                  assert status(method, url, options) == "404", (method, url)
              # The backends themselves are not the collector's peers.
              for name, port in [("loki", 3100), ("mimir", 8080), ("tempo", 4317), ("pyroscope", 4040)]:
                  unreachable(beta, "alloy", f"http://{ids[name]}.mesh:{port}/")

          with subtest("Grafana uses the password and tenant of each query gateway port"):
              def login(uid):
                  return grafana("/api/datasources/uid/" + uid)["basicAuthUser"]

              def query_status(method, kind, port, path, tenant="anonymous", credentials=None):
                  url = f"http://{ids[kind + '-query-gateway']}.mesh:{port}{path}"
                  auth = f"-u {credentials}" if credentials else ""
                  return alpha.succeed(inside(f"curl --silent --globoff --max-time 10 --output /dev/null --write-out '%{{http_code}}' {auth} -H 'X-Scope-OrgID: {tenant}' -X {method} '{url}'", "grafana")).strip()

              auth = {kind: login(uid) + ":public-test-" + uid for kind, uid in [
                  ("loki", "logs-alpha"), ("mimir", "metrics"), ("tempo", "traces"),
                  ("pyroscope", "profiles"), ("alertmanager", "alerts")
              ]}
              labels_path = "/loki/api/v1/labels"
              assert query_status("GET", "loki", 3100, labels_path, "alpha") == "401"
              assert query_status("GET", "loki", 3100, labels_path, "alpha", auth["loki"]) == "200"
              assert query_status("GET", "loki", 3100, labels_path, "beta", auth["loki"]) == "404"
              assert query_status("GET", "loki", 3102, labels_path, "beta", auth["loki"]) == "401"
              for backend, port, method, path, tenant in [
                  ("loki", 3100, "POST", "/loki/api/v1/push", "alpha"),
                  ("mimir", 8080, "POST", "/prometheus/config/v1/rules/check", "anonymous"),
                  ("tempo", 3200, "GET", "/config", "anonymous"),
                  ("pyroscope", 4040, "POST", "/push.v1.PusherService/Push", "anonymous"),
                  ("alertmanager", 9093, "POST", "/api/v2/alerts", "anonymous"),
              ]:
                  assert query_status(method, backend, port, path, tenant, auth[backend]) == "404", (backend, path)
                  unreachable(alpha, "grafana", f"http://{ids[backend]}.mesh:{port}/")

              # A gRPC frame carrying the TraceQL query "{}" in SearchRequest.
              frame = base64.b64encode(b"\x00\x00\x00\x00\x04\x42\x02{}").decode()
              url = f"http://{ids['tempo-query-gateway']}.mesh:3200/tempopb.StreamingQuerier/Search"
              headers = alpha.succeed(f"printf %s {frame} | base64 -d | " + inside(
                  curl + f"--http2-prior-knowledge --dump-header - --output /dev/null -u {auth['tempo']} "
                  f"-H 'Content-Type: application/grpc' -H 'TE: trailers' -H 'X-Scope-OrgID: anonymous' --data-binary @- '{url}'", "grafana"))
              assert "grpc-status: 0" in headers, headers

          with subtest("Loki live tail authenticates the data source on the WebSocket upgrade"):
              tail = "/loki/api/v1/tail?query=" + urllib.parse.quote('{source="workload-1"}')

              def upgrade(url, auth=""):
                  # The stream stays open after the response headers.
                  _, headers = alpha.execute(inside(
                      "curl --noproxy '*' --silent --http1.1 --max-time 2 --output /dev/null --dump-header - "
                      "-H 'Connection: Upgrade' -H 'Upgrade: websocket' -H 'Sec-WebSocket-Version: 13' "
                      "-H 'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==' -H 'X-Scope-OrgID: alpha' "
                      + auth + f" '{url}'", "grafana"))
                  return headers.splitlines()[0]

              assert "401" in upgrade(f"http://{ids['loki-query-gateway']}.mesh:3100{tail}")
              assert "101" in upgrade("http://127.0.0.1:3000" + proxy("logs-alpha", tail), "-u admin:public-test-admin")

          with subtest("only the provisioned data source can manage silences through the gateway"):
              assert query_status("GET", "alertmanager", 9093, "/api/v2/status") == "401"
              assert "versionInfo" in grafana(proxy("alerts", "/api/v2/status"))
              now = time.time()
              silence = {
                  "matchers": [{"name": "alertname", "value": "TestSilence", "isRegex": False, "isEqual": True}],
                  "startsAt": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(now - 1)),
                  "endsAt": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(now + 300)),
                  "createdBy": "test",
                  "comment": "monitoring fixture",
              }
              sid = grafana(proxy("alerts", "/api/v2/silences"), json.dumps(silence))["silenceID"]
              path = proxy("alerts", "/api/v2/silence/" + sid)
              assert grafana(path)["status"]["state"] == "active"
              grafana(path, method="DELETE")
              assert grafana(path)["status"]["state"] == "expired"

          with subtest("logs written while Loki is down arrive once it is back"):
              alpha.succeed("systemctl stop loki.service")
              journal_line("workload-2", "during-outage")
              time.sleep(15)
              alpha.succeed("systemctl start loki.service")
              alpha.wait_for_unit("loki.service", timeout=180)
              eventually("the line from the outage", lambda: lines("logs-alpha", '{source="workload-2"} |= "during-outage"'), timeout=150)

          with subtest("Beyla's metrics of a source's process reach Mimir as the source's"):
              # Scraped after Beyla measured the impostor's requests.
              series = eventually("Beyla's metrics", lambda: metrics(f'timestamp(http_server_request_duration_seconds_count{{source="front", endpoint="beyla", server_port="8000"}}) > {measured}'), timeout=150)
              labels = metrics('http_server_request_duration_seconds_count{source="front", endpoint="beyla", server_port="8000"}')[0]["metric"]
              assert labels["job"] == "front" and labels["machine"] == "beta" and labels["exported_instance"] == f"beta:{envoy_pid}", labels
              assert labels["http_response_status_code"] == "204", labels
              assert not metrics('{service_name="impostor"}'), "the impostor's metrics belong to no source"
              for panel in red["panels"]:
                  for target in panel["targets"]:
                      metrics(target["expr"].replace("$source", "front"))

          with subtest("Mimir's ruler detects a stopped Beyla through its failed scrape"):
              selector = 'source="alloy",endpoint="beyla",machine="beta"'
              eventually("Beyla's restart counter", lambda: metrics('node_systemd_service_restart_total{source="alloy",endpoint="beyla-systemd",machine="beta",name="alloy-beyla.service"} == 0'))
              eventually("Beyla's healthy scrape", lambda: metrics(f'up{{{selector}}} == 1'))
              beta.succeed("systemctl stop alloy-beyla.service")
              # The rule deliberately waits five minutes before notifying.
              eventually("the pending Beyla alert", lambda: metrics(f'ALERTS{{{selector},alertname="IdrAlloyTargetDown",alertstate="pending"}}'), timeout=200)

          with subtest("restoring the mirror clears the pool alert"):
              eventually("the healthy pool", lambda: metrics('node_zfs_zpool_state{machine="beta",zpool="testpool",state="online"} == 1'))
              eventually("the pool alert to clear", lambda: not alerts("IdrZfsPoolUnhealthy"))

          with subtest("freeing space and inodes clears both filesystem alerts"):
              eventually("the freed space", lambda: metrics(f'node_filesystem_avail_bytes{{{filesystem}}} > {available // 2}'))
              eventually("the freed inodes", lambda: metrics(f'node_filesystem_files_free{{{filesystem}}} == {inodes}'))
              eventually("the filesystem alerts to clear", lambda: not metrics(f'ALERTS{{{filesystem}}}'))

          with subtest("the gateway accepts the previous login while Grafana switches to the promoted one"):
              old_user = login("logs-beta")
              old_password = alpha.succeed("cat ${betaPassword.path}").strip()
              alpha.succeed("/run/booted-system/specialisation/promoted/bin/switch-to-configuration test", timeout=90)
              eventually("the promoted login", lambda: login("logs-beta") != old_user)
              eventually("a query with the new login", lambda: streams("logs-beta", '{source="workload-1"}'))
              assert query_status("GET", "loki", 3102, labels_path, "beta", f"{old_user}:{old_password}") == "200"
        '';
    });
  };
}
