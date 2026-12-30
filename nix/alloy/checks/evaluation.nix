# Evaluated only, but for the configurations that Alloy validates and the
# checks of the alert groups: what the collector of a machine runs for its
# sources and routes, what a backend gets from its sink modules, its ruler
# too, what an egress gateway grants to sinks outside the mesh, and the
# mistakes that evaluation refuses.
top: {lib, ...}: {
  perSystem = {pkgs, ...}: let
    inherit (pkgs.pkgsLinux.stdenv.hostPlatform) system;
    alloyId = "a110c0000001";
    ids = {
      loki-alpha = "10c100000001";
      loki-beta = "10c100000002";
      metrics = "3131c0000001";
      traces = "7e3700000001";
      profiles = "9a7000000001";
      profiles-b = "9a7000000002";
    };
    psk = name: {exec = "printf %s test-psk-${name}";};
    # Backends of another cluster, as of another project.
    shopPrefix = "fd7a:3e19:c204";
    shopIds = {
      logs = "5e0b00000001";
      metrics = "5e0b00000002";
    };
    # The collector's link to that cluster, the same on every machine.
    linkId = builtins.substring 0 12 (builtins.hashString "sha256" "${alloyId}:shop");
    shopCluster = {
      idr.mesh = {
        defaultEtcd = "main";
        etcd.shop = {
          ipv6Prefix = shopPrefix;
          endpoint = "http://shop.etcd.internal:1023";
          username = "mesh-shop";
          password.exec = "printf password";
        };
      };
    };
    base = hostName: {
      imports = builtins.attrValues {inherit (top.self.modules.nixos) mesh sops secrets systemd telemetry alloy;};
      boot.loader.grub.enable = false;
      fileSystems."/" = {
        device = "none";
        fsType = "tmpfs";
      };
      system.stateVersion = "26.11";
      networking.hostName = hostName;
      idr.mesh = {
        enable = true;
        etcd.main = {
          ipv6Prefix = "fd00:1234:5678";
          endpoint = "http://main.etcd.internal:1023";
          username = "mesh";
          password.exec = "printf password";
        };
      };
    };
    machine = hostName: modules:
      (top.inputs.nixpkgs.lib.nixosSystem {
        inherit system;
        specialArgs = {inherit (top) inputs;};
        modules = [(base hostName)] ++ modules;
      })
      .config;
    failed = config: map (assertion: assertion.message) (lib.filter (assertion: !assertion.assertion) config.assertions);
    refuses = config: text: lib.any (lib.hasInfix text) (failed config);
    # A value whose evaluation fails, as for an option without a definition.
    throws = value: !(builtins.tryEval (builtins.deepSeq value null)).success;

    workload = id: extra: {
      imports = [top.self.modules.service.mesh];
      idr.mesh.id = id;
      process.argv = ["/bin/workload"];
      idr.telemetry = extra;
    };
    # A ruler's rule groups by tenant, namespace and name, which merge when
    # machines set them alike, as Loki's and Mimir's modules declare them.
    rules = kind: {lib, ...}: {
      options.idr.${kind}.rules = lib.mkOption {
        type = lib.types.attrsOf (lib.types.attrsOf (lib.types.attrsOf (lib.mkOptionType {
          name = "ruleGroup";
          merge = lib.mergeEqualOption;
        })));
        default = {};
      };
    };
    # A backend's own declaration of what the sink modules tell it, as Loki's
    # module declares it.
    lokiCollectors = {lib, ...}: {
      imports = [(rules "loki")];
      options.idr.loki.collectors = lib.mkOption {
        type = lib.types.attrsOf (lib.types.submodule {
          options = {
            ports = lib.mkOption {type = lib.types.listOf lib.types.port;};
            buffers = lib.mkOption {type = lib.types.listOf lib.types.int;};
            labels = lib.mkOption {type = lib.types.listOf lib.types.str;};
          };
        });
        default = {};
      };
    };

    collector = {
      system.services.alloy = {
        imports = [top.self.modules.service.alloy];
        idr.mesh.id = alloyId;
        idr.alloy = {
          sinks = {
            loki-alpha = {
              kind = "loki";
              id = ids.loki-alpha;
              psk = psk "loki-alpha";
            };
            loki-beta = {
              kind = "loki";
              id = ids.loki-beta;
              psk = psk "loki-beta";
              tenant = "beta";
              buffer = "24h";
            };
            metrics = {
              kind = "mimir";
              id = ids.metrics;
              psk = psk "metrics";
              buffer = "2h";
            };
            traces = {
              kind = "tempo";
              id = ids.traces;
              psk = psk "traces";
              queueSize = "64MiB";
            };
            profiles = {
              kind = "pyroscope";
              id = ids.profiles;
              psk = psk "profiles";
            };
            profiles-b = {
              kind = "pyroscope";
              id = ids.profiles-b;
              psk = psk "profiles-b";
            };
          };
          routes = [
            # Logs of workload-1 and workload-2 to one Loki, of workload-1
            # and workload-3 to another.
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
            # Every signal of the team's sources, each to its sink.
            {
              match.team = "shop";
              to = ["loki-beta" "metrics" "traces" "profiles"];
            }
            {
              from = ["shop"];
              signals = ["profiles"];
              to = ["profiles-b"];
            }
            {
              from = ["host" "kernel" "audit" "ssh" "admin-session" "unattributed"];
              except = ["unattributed"];
              signals = ["logs"];
              to = ["loki-alpha"];
            }
            {
              from = ["host" "alloy" "idr-mesh" "plain"];
              signals = ["metrics"];
              to = ["metrics"];
            }
            {
              from = ["workload-3"];
              signals = ["traces"];
              to = ["traces"];
            }
            # Dropped on purpose.
            {
              from = ["plain"];
              signals = ["traces"];
              to = [];
            }
            {
              from = ["workload-3"];
              signals = ["metrics"];
              to = [];
            }
            # Computed for a machine without workload-9, or for one whose
            # logs stay: they take nothing.
            {
              from = lib.optional false "workload-9";
              to = ["loki-beta" "metrics"];
            }
            {
              signals = lib.optional false "logs";
              to = ["loki-alpha"];
            }
          ];
        };
      };
    };
    # A dashboard with a panel on each input.
    panelsOn = inputs:
      builtins.toFile "dashboard.json" (builtins.toJSON {
        title = "Dashboard";
        panels = map (input: {datasource.uid = "\${${input}}";}) inputs;
      });
    # A Grafana's dashboards, by the sinks whose tenants its data sources
    # read.
    grafanaDashboards = extra:
      top.idr-lib.alloy.dashboards ({
          service = "alloy";
          datasources = {
            logs-a = "loki-alpha";
            logs-b = "loki-beta";
            metrics = ["metrics"];
          };
        }
        // extra);
    # Alert groups follow the signal that they query.
    availability.rules.ShopDown.expr = ''up{source="shop"} == 0'';
    errors = source: {
      language = "logql";
      rules.Errors.expr = ''count_over_time({source="${source}"} |= "error" [5m]) > 0'';
    };
    sources = {
      system.services = {
        workload-1 = workload "111111111111" {
          # Its metrics go nowhere, and its group with them.
          alerts.unrouted.rules.Down.expr = ''up{source="workload-1"} == 0'';
          alerts.errors = errors "workload-1";
          dashboards.journal = {
            file = panelsOn ["logs"];
            inputs.logs.signal = "logs";
          };
        };
        workload-2 = workload "222222222222" {};
        workload-3 = workload "333333333333" {
          traces.spans = {};
          metrics.otel = {};
        };
        shop = workload "555555555555" {
          labels.team = "shop";
          metrics.app = {
            format = "prometheus";
            tcp = {
              port = 9100;
              interval = "5s";
            };
          };
          metrics.status = {
            format = "prometheus";
            file = "/run/shop/status.prom";
          };
          metrics.otel = {};
          traces.spans = {};
          logs.events = {};
          profiles.cpu.tcp.port = 6060;
          profiles.sdk.format = "pyroscope";
          alerts = {
            inherit availability;
            errors = errors "shop";
          };
          dashboards.overview = {
            file = panelsOn ["metrics" "logs"];
            folder = "Shop";
            sourceVariable = "source";
            inputs = {
              metrics.signal = "metrics";
              logs = {
                signal = "logs";
                label = "Logs";
              };
            };
          };
        };
        # A modular service outside the mesh.
        plain = {
          process.argv = ["/bin/plain"];
          idr.telemetry = {
            metrics.app = {
              format = "prometheus";
              tcp = {
                port = 9101;
                path = "/stats";
                interval = "30s";
              };
            };
            traces.spans = {};
          };
        };
      };
      idr.telemetry = {
        labels.environment = "test";
        sources = {
          ssh = {
            units = ["sshd.socket" "sshd@.service"];
            labels.tier = "base";
            alerts.errors = errors "ssh";
          };
          # One instance of the template, which a source of its own claims.
          admin-session.units = ["sshd@admin.service"];
          # The rule reads its own alert's series, which carry this label.
          host.alerts.idr-filesystem.rules.IdrFilesystemStatsUnavailable.labels.severity = "page";
        };
      };
    };
    # Backends of the collector's sinks on its own machine: one whose module
    # declares what a Loki reads from its collectors, and a plain mesh
    # service.
    backends = {config, ...}: let
      self = {inherit config;};
    in {
      system.services.logs = {
        imports =
          [top.self.modules.service.mesh lokiCollectors]
          ++ top.idr-lib.alloy.sinkModules {
            service = "alloy";
            sink = "loki-beta";
          } {inherit self;};
        idr.mesh.id = ids.loki-beta;
        process.argv = ["/bin/logs"];
      };
      system.services.tsdb = {
        imports =
          [top.self.modules.service.mesh]
          ++ top.idr-lib.alloy.sinkModules {
            service = "alloy";
            sink = "metrics";
          } {inherit self;};
        idr.mesh.id = ids.metrics;
        process.argv = ["/bin/tsdb"];
      };
    };
    # The framework's own sources, which the routes leave out, are dropped.
    dropRest = {system.services.alloy.idr.alloy.routes = [{to = [];}];};
    # Sinks in the other cluster.
    linked = {
      imports = [shopCluster];
      system.services.alloy.idr.alloy.sinks = {
        shop-logs = {
          kind = "loki";
          id = shopIds.logs;
          cluster = "shop";
          psk = psk "shop-logs";
        };
        shop-metrics = {
          kind = "mimir";
          id = shopIds.metrics;
          cluster = "shop";
          psk = psk "shop-metrics";
        };
      };
    };
    # What the collector's own rules make of a tenant's series, tested while
    # the machine is built.
    ownTests = let
      series = name: labels: values: {
        series = "${name}{${lib.concatStringsSep ", " (lib.mapAttrsToList (label: value: "${label}=${builtins.toJSON value}") labels)}}";
        inherit values;
      };
      journal = machine: {
        source = "alloy";
        inherit machine;
        component_id = "loki.source.journal.k_logs";
      };
      exporter = {
        source = "alloy";
        machine = "m1";
        component_id = "otelcol.exporter.otlphttp.k_logs";
        error_type = "InvalidArgument";
      };
      pool = state: {
        source = "host";
        endpoint = "node";
        machine = "m1";
        state = "CA";
        exported_state = state;
        zpool = "storage";
        exported_zpool = "p1";
      };
      disk = {
        source = "host";
        endpoint = "node";
        machine = "m1";
        fstype = "tmpfs";
        exported_fstype = "ext4";
        mountpoint = "data";
        exported_mountpoint = "/data";
      };
      node = {inherit (disk) source endpoint machine;};
      filesystem = labels: readonly: [
        (series "node_filesystem_readonly" labels "${readonly}x16")
        (series "node_filesystem_size_bytes" labels "100x16")
        (series "node_filesystem_avail_bytes" labels "14x15 15")
        (series "node_filesystem_files" labels "100x16")
        (series "node_filesystem_files_free" labels "4x15 5")
      ];
      capacityAlert = alertname: summary:
        map (minute: {
          inherit alertname;
          eval_time = "${toString minute}m";
          exp_alerts = lib.optional (minute == 15) {
            exp_labels = disk;
            exp_annotations = {inherit summary;};
          };
        }) [14 15 16];
      # The percentage that the alert reports by minute, null while it does
      # not fire.
      pressureAlert = alertname: resource:
        lib.mapAttrsToList (minute: percentage: {
          inherit alertname;
          eval_time = "${minute}m";
          exp_alerts = lib.optional (percentage != null) {
            exp_labels = node;
            exp_annotations.summary = "${resource} pressure stalled all active tasks on m1 for ${percentage} of the time.";
          };
        });
      nodeCollector = collector: node // {inherit collector;};
      # Beside a host label that is itself the name of a required collector.
      relabelledCollector = exported_collector: nodeCollector "cpu" // {inherit exported_collector;};
      failingCollectors = map nodeCollector ["cpu" "meminfo" "filesystem" "vmstat"] ++ [(relabelledCollector "meminfo")];
    in {
      idr.telemetry.sources.host.alerts.idr-collectors.tests = [
        {
          interval = "1m";
          # Failures from 5m to 16m. Then a machine whose collector recovers
          # in between, one that stops reporting, collectors that a machine
          # may lack, and series of the same name from elsewhere.
          input_series =
            map (labels: series "node_scrape_collector_success" labels "1x4 0x11 1x4") failingCollectors
            ++ [
              (series "node_scrape_collector_success" (nodeCollector "cpu" // {machine = "m2";}) "1x4 0x5 1 0x9")
              (series "node_scrape_collector_success" (nodeCollector "cpu" // {machine = "m3";}) "0x5 stale _x15")
            ]
            ++ map (labels: series "node_scrape_collector_success" labels "0x21") [
              (nodeCollector "nvme")
              (relabelledCollector "nvme")
              (nodeCollector "cpu" // {source = "shop";})
              (nodeCollector "cpu" // {endpoint = "files";})
            ];
          alert_rule_test = map (minute: {
            alertname = "IdrHostCollectorFailed";
            eval_time = "${toString minute}m";
            exp_alerts = lib.optionals (lib.elem minute [15 16]) (map (labels: {
                exp_labels = labels;
                exp_annotations.summary = "The ${labels.exported_collector or labels.collector} collector of node metrics on m1 keeps failing.";
              })
              failingCollectors);
          }) [14 15 16 17];
        }
      ];
      idr.telemetry.sources.host.alerts.idr-filesystem.tests = [
        {
          interval = "1m";
          input_series =
            filesystem disk "0"
            ++ filesystem (disk // {exported_mountpoint = "/archive";}) "1"
            ++ filesystem (disk
              // {
                fstype = "ext4";
                exported_fstype = "tmpfs";
              }) "0"
            ++ filesystem (node
              // {
                fstype = "ramfs";
                mountpoint = "/tmp";
              }) "0";
          alert_rule_test =
            capacityAlert "IdrFilesystemSpaceLow" "/data on m1 has 14% of its space available."
            ++ capacityAlert "IdrFilesystemInodesLow" "/data on m1 has 4% of its inodes available.";
        }
        (let
          mount = disk // {device = "/dev/sda1";};
          errors = labels: series "node_filesystem_device_error" (mount // labels);
        in {
          interval = "1m";
          # Failures from 5m to 58m, with no samples from 40m to 43m, when the
          # last success is out of range. Then a mount and a machine that were
          # never readable, a machine that fails too briefly, one that stops
          # reporting, and series of the same name from elsewhere.
          input_series = [
            (errors {} "0x4 1x34 stale _x3 1x14 0x1")
            (errors {exported_mountpoint = "/private";} "1x60")
            (errors {machine = "m2";} "1x60")
            (errors {machine = "m3";} "0x4 1x8 0x46")
            (errors {machine = "m4";} "0x4 1x5 stale _x49")
            (errors {source = "shop";} "0x4 1x55")
            (errors {endpoint = "files";} "0x4 1x55")
          ];
          alert_rule_test = map (minute: {
            alertname = "IdrFilesystemStatsUnavailable";
            eval_time = "${toString minute}m";
            exp_alerts = lib.optional (lib.elem minute [15 39 54 58]) {
              exp_labels = mount // {severity = "page";};
              exp_annotations.summary = "Alloy can no longer read the filesystem statistics of /data on m1.";
            };
          }) [14 15 39 40 53 54 58 59];
        })
      ];
      idr.telemetry.sources.host.alerts.idr-memory.tests = [
        {
          interval = "1m";
          # A kill at 11m, then a reboot at 32m that resets the counter, and
          # a service's counter of the same name.
          input_series = [
            (series "node_vmstat_oom_kill" node "3x10 4x20 0x10")
            (series "node_vmstat_oom_kill" (node // {source = "shop";}) "0+1x40")
          ];
          alert_rule_test = map (minute: {
            alertname = "IdrHostOomKill";
            eval_time = "${toString minute}m";
            exp_alerts = lib.optional (lib.elem minute [11 19]) {
              exp_labels = node;
              exp_annotations.summary = "The kernel on m1 killed a process to free memory.";
            };
          }) [10 11 19 21 35];
        }
        {
          interval = "1m";
          # Stalls for half of the time from 5m to 17m, which the range holds
          # until 20m. Then a machine that stalls too briefly, one at exactly
          # the threshold, and a service's counter of the same name.
          input_series = [
            (series "node_pressure_memory_stalled_seconds_total" node "100x5 130+30x11 460x10")
            (series "node_pressure_memory_stalled_seconds_total" (node // {machine = "m2";}) "100x5 130+30x5 280x16")
            (series "node_pressure_memory_stalled_seconds_total" (node // {machine = "m3";}) "100+6x28")
            (series "node_pressure_memory_stalled_seconds_total" (node // {source = "shop";}) "100+30x28")
          ];
          alert_rule_test = pressureAlert "IdrHostMemoryPressure" "Memory" {
            "15" = null;
            "16" = "50%";
            "20" = "12.5%";
            "21" = null;
          };
        }
      ];
      idr.telemetry.sources.host.alerts.idr-io.tests = [
        {
          interval = "1m";
          # Stalls for half of the time from 5m to 25m, which exceeds the
          # threshold from 7m to 27m. Then a machine that stalls too briefly,
          # one at exactly the threshold, and a service's counter of the same
          # name.
          input_series = [
            (series "node_pressure_io_stalled_seconds_total" node "100x5 130+30x19 700x10")
            (series "node_pressure_io_stalled_seconds_total" (node // {machine = "m2";}) "100x5 130+30x13 520x16")
            (series "node_pressure_io_stalled_seconds_total" (node // {machine = "m3";}) "100+12x36")
            (series "node_pressure_io_stalled_seconds_total" (node // {source = "shop";}) "100+30x36")
          ];
          alert_rule_test = pressureAlert "IdrHostIoPressure" "I/O" {
            "21" = null;
            "22" = "50%";
            "27" = "25%";
            "28" = null;
          };
        }
      ];
      idr.telemetry.sources.host.alerts.idr-zfs.tests = [
        {
          interval = "1m";
          input_series = [
            (series "node_zfs_zpool_state" (pool "online") "1 0 1")
            (series "node_zfs_zpool_state" (pool "degraded") "0 1 0")
          ];
          alert_rule_test = [
            {
              eval_time = "1m";
              alertname = "IdrZfsPoolUnhealthy";
              exp_alerts = [
                {
                  exp_labels = pool "degraded";
                  exp_annotations.summary = "ZFS pool p1 on m1 is degraded.";
                }
              ];
            }
            {
              eval_time = "2m";
              alertname = "IdrZfsPoolUnhealthy";
              exp_alerts = [];
            }
          ];
        }
      ];
      system.services.alloy.idr.telemetry.alerts.idr-alloy.tests = [
        {
          interval = "1m";
          input_series = [
            (series "up" {
                source = "shop";
                machine = "m1";
                endpoint = "app";
              }
              "0x20")
            # A standby, whose unit does not run.
            (series "up" {
                source = "standby";
                machine = "m1";
                endpoint = "app";
              }
              "0x20")
            (series "idr_mesh_workload_active" {
                source = "idr-mesh";
                machine = "m1";
                workload = "standby";
              }
              "0x20")
            (series "idr_mesh_workload_active" {
                source = "idr-mesh";
                machine = "m1";
                workload = "shop";
              }
              "1x20")
            # A reader that reads nothing, one that drops what it reads,
            # one that reads.
            (series "loki_source_journal_target_lines_total" (journal "m1") "5x40")
            (series "loki_source_journal_target_lines_total" (journal "m2") "5x40")
            (series "loki_source_journal_target_parsing_errors_total" (journal "m2" // {error = "empty_labels";}) "0+3x40")
            (series "loki_source_journal_target_lines_total" (journal "m3") "0+1x40")
            # The reader of a container that writes nothing.
            (series "loki_source_journal_target_lines_total" (journal "m1" // {component_id = "loki.source.journal.c_web__k_logs";}) "5x40")
            # Appears with the first logs that a sink refuses.
            (series "otelcol_exporter_send_failed_log_records_total" exporter "_x10 4x20")
            (series "otelcol_exporter_send_failed_log_records_total" (exporter // {machine = "m2";}) "_x10 0x20")
          ];
          alert_rule_test = [
            {
              eval_time = "10m";
              alertname = "IdrAlloyTargetDown";
              exp_alerts = [
                {
                  exp_labels = {
                    source = "shop";
                    machine = "m1";
                    endpoint = "app";
                  };
                  exp_annotations.summary = "The collector on m1 cannot pull app of shop.";
                }
              ];
            }
            {
              eval_time = "35m";
              alertname = "IdrAlloyJournalStalled";
              exp_alerts = [
                {
                  exp_labels = journal "m1";
                  exp_annotations.summary = "loki.source.journal.k_logs on m1 reads nothing from the journal.";
                }
              ];
            }
            {
              eval_time = "12m";
              alertname = "IdrAlloyOtlpRefused";
              exp_alerts = [
                {
                  exp_labels = exporter;
                  exp_annotations.summary = "The sink of otelcol.exporter.otlphttp.k_logs on m1 refused data for good.";
                }
              ];
            }
            {
              eval_time = "25m";
              alertname = "IdrAlloyOtlpRefused";
              exp_alerts = [];
            }
          ];
        }
      ];
    };
    # A secret in place of a value of a generated component.
    token = {
      system.services.alloy = {config, ...}: {
        idr.secrets.token.exec = "printf %s test-token";
        idr.alloy.components."prometheus.remote_write".${config.idr.alloy.sinks.metrics.destinationLabel}.endpoint = top.idr-lib.alloy.block {
          bearer_token = config.idr.secrets.token;
        };
      };
    };
    # Backends outside the mesh, through an egress gateway: an OTLP endpoint
    # with basic authentication, which keeps the types of scraped metrics,
    # and a Loki on a port of its own with a bearer token.
    gatewayId = "e9e55e000001";
    outbound = {
      system.services.alloy = {config, ...}: {
        imports = [top.self.modules.service.alloy];
        idr.mesh.id = alloyId;
        idr.envoy.gateways.outbound = {
          id = gatewayId;
          psk = psk "outbound";
        };
        idr.secrets.cloud.exec = "printf %s test-cloud-password";
        idr.alloy = {
          stabilityLevel = "experimental";
          sinks = {
            cloud = {
              kind = "otlp";
              url = "https://otlp.example.net/otlp";
              egressGateway = "outbound";
              keepMetricTypes = true;
              auth.basic = {
                username = "123456";
                password = config.idr.secrets.cloud;
              };
            };
            cloud-logs = {
              kind = "loki";
              url = "https://logs.example.net:3100";
              egressGateway = "outbound";
              # A source in place of a declared secret.
              auth.bearer.exec = "printf %s test-logs-token";
            };
            # Over plain HTTP, without credentials, and with the whole
            # remote-write URL.
            archive = {
              kind = "mimir";
              url = "http://metrics.example.net/api/v1/write";
              egressGateway = "outbound";
            };
          };
          routes = [
            {
              from = ["shop"];
              signals = ["logs"];
              to = ["cloud-logs"];
            }
            {
              from = ["shop"];
              signals = ["metrics"];
              to = ["archive"];
            }
            {to = ["cloud"];}
          ];
        };
      };
    };
    # Impermanence, as the preset turns it on.
    impermanence = {lib, ...}: {
      imports = [top.self.modules.nixos.impermanence];
      options.idr.preset.impermanence = {
        enable = lib.mkOption {default = true;};
        persistDir = lib.mkOption {default = "/persist";};
      };
    };

    zfs = {
      boot.supportedFilesystems = ["zfs"];
      networking.hostId = "abc12345";
    };
    generated = {
      sops.age.keyFile = "/run/keys/test.age";
      system.services.alloy.idr.alloy.sinks.metrics.psk = lib.mkForce {
        sopsFile = builtins.toFile "metrics.enc.json" "{}";
        key = "psk";
        generate.wireguard.psk = true;
      };
    };
    # Alloy discovers the sources of its journal while finding its own secrets.
    certified = machine "alloy-certificates" [
      collector
      sources
      backends
      dropRest
      top.self.modules.nixos.certificates
      {
        system.services.shop = {config, ...}: {
          imports = [top.self.modules.service.certificates];
          idr.certificates.test = {
            id = "ca0000000001";
            psk = psk "ca";
            rootCertificate = ../../etcd/checks/fixtures/ca.pem;
            issue.client.client.commonName = "shop";
          };
          idr.secrets-used = [config.idr.certificates.test.issue.client.certKey];
        };
      }
    ];
    collecting = machine "alloy-test" [collector generated sources backends impermanence dropRest token ownTests linked zfs];
    service = collecting.system.services.alloy;
    inherit (service.idr.alloy) components;
    inherit (service.idr.telemetry.collector) inventory;
    renderedOf = service: top.idr-lib.alloy.render {inherit (service.idr.alloy) blocks components;};
    rendered = renderedOf service;
    configuration = collecting.environment.etc."system-services/alloy/config.alloy".source;
    profilerConfiguration = collecting.environment.etc."system-services/alloy/ebpf.alloy".source;
    # The rendered components by `<type>.<label>`: each ends at a closing
    # brace without indentation.
    chunksOf = rendered:
      lib.listToAttrs (lib.concatMap (chunk: let
        header = builtins.match "([a-z_.]+) \"([^\"]+)\" \\{" (lib.head (lib.splitString "\n" chunk));
      in
        lib.optional (header != null) (lib.nameValuePair "${lib.head header}.${lib.last header}" chunk))
      (lib.splitString "\n}\n" rendered));
    chunks = chunksOf rendered;
    count = text: chunk: lib.length (lib.filter lib.isList (builtins.split text chunk));
    ofType = type: lib.filterAttrs (id: _: lib.hasPrefix "${type}." id) chunks;
    metricsLabel = service.idr.alloy.sinks.metrics.destinationLabel;
    shopMetricsLabel = service.idr.alloy.sinks.shop-metrics.destinationLabel;
    secondsIn = argument: chunk: let
      found = builtins.match ".*\n  ${argument} = \"([0-9]+)s\"\n.*" chunk;
    in
      if found == null
      then null
      else lib.toInt (lib.head found);

    keeps = sink: (lib.last components."loki.relabel".${sink}.rule).body;
    statementsOf = block: block.body.statements;

    other = machine "other" [
      shopCluster
      {
        system.services.logs = {
          imports =
            [top.self.modules.service.mesh lokiCollectors]
            ++ top.idr-lib.alloy.sinkModules {
              service = "alloy";
              sink = "loki-alpha";
            } {collector.config = collecting;};
          idr.mesh.id = ids.loki-alpha;
          process.argv = ["/bin/logs"];
        };
        # A backend of the other cluster.
        system.services.shop-logs = {
          imports =
            [top.self.modules.service.mesh lokiCollectors]
            ++ top.idr-lib.alloy.sinkModules {
              service = "alloy";
              sink = "shop-logs";
            } {collector.config = collecting;};
          idr.mesh = {
            id = shopIds.logs;
            etcd = "shop";
          };
          process.argv = ["/bin/logs"];
        };
      }
    ];
    # A second machine whose shop has a group more, and a ruler that takes
    # the groups of both.
    replica = machine "alloy-replica" [
      collector
      generated
      sources
      dropRest
      {system.services.shop.idr.telemetry.alerts.latency.rules.ShopSlow.expr = "shop_latency_seconds > 1";}
    ];
    ruler = machine "ruler" [
      {
        sops.age.keyFile = "/run/keys/test.age";
        system.services.tsdb = {
          imports =
            [top.self.modules.service.mesh (rules "mimir")]
            ++ top.idr-lib.alloy.sinkModules {
              service = "alloy";
              sink = "metrics";
            } {
              first.config = collecting;
              second.config = replica;
            };
          idr.mesh.id = ids.metrics;
          process.argv = ["/bin/tsdb"];
        };
      }
    ];
    errorsGroup = source: {
      name = "errors";
      rules = [
        {
          alert = "Errors";
          expr = ''count_over_time({source="${source}"} |= "error" [5m]) > 0'';
        }
      ];
    };
    elsewhere = machine "elsewhere" [
      {
        system.services.logs = {
          imports = [top.self.modules.service.mesh service.idr.alloy.sinks.loki-alpha.module];
          idr.mesh.id = "666666666666";
          process.argv = ["/bin/logs"];
        };
        # The ID of a sink of the other cluster, in the collector's.
        system.services.shop-logs = {
          imports = [top.self.modules.service.mesh service.idr.alloy.sinks.shop-logs.module];
          idr.mesh.id = shopIds.logs;
          process.argv = ["/bin/logs"];
        };
        # A sink outside the mesh has no backend on it.
        system.services.cloud = {
          imports =
            [top.self.modules.service.mesh]
            ++ top.idr-lib.alloy.sinkModules {
              service = "alloy";
              sink = "cloud";
            } {collector.config = external;};
          idr.mesh.id = "777777777777";
          process.argv = ["/bin/cloud"];
        };
      }
    ];
    stored = machine "alloy-test" [
      collector
      sources
      impermanence
      dropRest
      {system.services.alloy.idr.dataDirs.default.path = "/data/alloy";}
    ];
    refused = machine "alloy-test" [
      collector
      sources
      {
        services.journald.settings.Journal.Storage = "volatile";
        idr.telemetry.sources.files-only.logs.local = {
          format = "text";
          file = "/run/files-only/messages.log";
        };
        boot.kernel.sysctl."kernel.kptr_restrict" = 2;
        system.services = {
          workload-2.idr.telemetry = {
            profiles.cpu.tcp.port = 6061;
            journal.stages = [
              {
                "stage.match" = [
                  {selector = "{unit=\"workload-2.service\"}";}
                  {"stage.labels".values.source = "";}
                  {
                    "stage.regex" = {
                      expression = "(?P<source>.+)";
                      labels_from_groups = true;
                    };
                  }
                  [{"stage.drop".expression = "noise";}]
                ];
              }
              {selector = "{source=\"host\"}";}
            ];
          };
          workload-1.idr.telemetry.beyla = {
            enable = true;
            instrument = [{exe_path = "*/bin/workload";}];
          };
          shop-api = workload "777777777777" {
            metrics.app = {
              format = "prometheus";
              tcp.port = 9200;
            };
          };
          shop_api = workload "888888888888" {
            metrics.app = {
              format = "prometheus";
              tcp.port = 9201;
            };
          };
          alloy.idr.alloy = {
            ebpf.receiverPort = 9099;
            # Would send a copy of the journal past the stages of workload-2,
            # and replace those stages.
            components."loki.source.journal".k_loki_alpha.forward_to = map top.idr-lib.alloy.expr ["loki.process.j_loki_alpha.receiver" "loki.process.k_loki_alpha.receiver"];
            components."loki.process".j_loki_alpha."stage.match" = [];
            sinks = {
              loki-gamma = {
                kind = "loki";
                id = ids.loki-alpha;
                psk = psk "loki-gamma";
              };
              own = {
                kind = "mimir";
                id = alloyId;
                psk = psk "own";
              };
              short = {
                kind = "mimir";
                id = "3131c0000002";
                psk = psk "short";
                buffer = "30s";
                queueSize = "0KiB";
                keepMetricTypes = true;
              };
              # loki-beta's backend, in a cluster that the machine lacks.
              remote = {
                kind = "loki";
                id = ids.loki-beta;
                cluster = "absent";
                psk = psk "loki-beta";
                tenant = "remote";
              };
              home = {
                kind = "mimir";
                id = "3131c0000003";
                cluster = "main";
                psk = psk "home";
              };
              # Backends outside the mesh, given wrong.
              both = {
                kind = "otlp";
                id = "0e0e00000001";
                psk = psk "both";
                url = "https://both.example.net";
              };
              # At the default stability level.
              neither = {
                kind = "otlp";
                keepMetricTypes = true;
              };
              tunneled = {
                kind = "loki";
                id = "0e0e00000002";
                psk = psk "tunneled";
                egressGateway = "outbound";
              };
              creds = {
                kind = "tempo";
                url = "https://traces.example.net";
                egressGateway = "nowhere";
                auth = {
                  basic = {
                    username = "user";
                    password.exec = "printf password";
                  };
                  bearer.exec = "printf token";
                };
              };
              direct = {
                kind = "pyroscope";
                url = "https://profiles.example.net:8443";
              };
              exposed = {
                kind = "loki";
                url = "http://exposed.example.net";
                auth.bearer.exec = "printf token";
              };
            };
            routes = [
              {
                from = ["shop-api" "shop_api"];
                signals = ["metrics"];
                to = ["metrics"];
              }
              {
                from = ["alloy"];
                signals = ["metrics"];
                to = ["short"];
              }
              {
                signals = ["logs"];
                to = ["metrics" "nowhere"];
              }
            ];
          };
        };
      }
    ];
    external = machine "alloy-external" [
      outbound
      sources
      {
        system.services.shop.idr.telemetry = {
          labels.cost_center = "platform";
          # Its logs go to both sinks.
          journal.stages = [
            {
              "stage.replace" = {
                expression = "token=(\\S+)";
                replace = "redacted";
              };
            }
            {
              "stage.match" = [
                {selector = "{unit=\"shop.service\"} |= \"probe\"";}
                {"stage.regex".expression = "status=(?P<status>[0-9]+)";}
                {
                  "stage.drop" = {
                    source = "status";
                    value = "200";
                  };
                }
              ];
            }
          ];
        };
        # An implicit source, whose logs go to the otlp sink alone.
        idr.telemetry.sources.host.journal.stages = [{"stage.decolorize" = {};}];
      }
    ];
    outside = external.system.services.alloy;
    outsideComponents = outside.idr.alloy.components;
    outsideRendered = renderedOf outside;
    outsideChunks = chunksOf outsideRendered;
    # The egress, which takes the collector's gateway module.
    egress = machine "egress" [
      {
        # The forward proxy's DNS.
        networking.nameservers = ["192.0.2.53"];
        system.services.egress = {
          imports = [top.self.modules.service.envoy outside.idr.envoy.gateways.outbound.module];
          idr.mesh.id = gatewayId;
          idr.forwardProxy.enable = true;
          idr.envoy.caSecret = {
            path = "/run/test-secrets/egress-ca";
            group = "root";
            reloadTarget = "test-secrets.target";
            restartTarget = "test-secrets.target";
          };
        };
      }
    ];
    contained = machine "contained" [collector {boot.isContainer = true;}];
    # NixOS containers, as the preset declares them.
    nixosContainers = names: {lib, ...}: {
      imports = [(import ../../preset/base/nixos-containers.nix top)];
      options.idr.preset.base.enable = lib.mkOption {default = true;};
      config.containers = lib.genAttrs names (_: {});
    };
    containing = machine "alloy-test" [
      collector
      sources
      dropRest
      (nixosContainers ["web" "db" "alloy-test"])
      {
        containers.web.config.networking.hostName = "elsewhere";
        containers.db.privateUsers = "pick";
        idr.telemetry.sources = {
          console-only.units = ["container@unmanaged.service"];
          file-logs.logs.local = {
            format = "text";
            file = "/run/file-logs/messages.log";
          };
        };
        system.services.alloy.idr.alloy.routes = [
          {
            from = ["container-web"];
            to = ["loki-alpha" "loki-beta" "profiles"];
          }
          {
            from = ["container-alloy-test" "console-only" "file-logs"];
            signals = ["logs"];
            to = ["loki-beta"];
          }
        ];
      }
    ];
    withContainers = containing.system.services.alloy;
    containerChunks = chunksOf (renderedOf withContainers);
    unaddressed = machine "alloy-test" [collector {system.services.alloy.idr.alloy.routes = [{from = ["shop"];}];}];
    # Without the eBPF profiler: turned off, and where no profiles reach a
    # pyroscope sink.
    # With it off, the kernel may hide its symbols.
    unprofiling = machine "alloy-test" [
      collector
      sources
      dropRest
      {
        system.services.alloy.idr.alloy.ebpf.enable = false;
        boot.kernel.sysctl."kernel.kptr_restrict" = 2;
      }
    ];
    unprofiled = machine "alloy-test" [
      collector
      sources
      zfs
      {
        # Leave host metrics unrouted. The pool alert must not require them.
        system.services.alloy.idr.alloy.routes = lib.mkForce [
          {
            except = ["host"];
            signals = ["logs" "metrics" "traces"];
            to = ["loki-alpha" "metrics" "traces"];
          }
          {
            except = ["host"];
            to = [];
          }
        ];
      }
    ];
    # Beyla instruments the shop, whose spans and metrics go to sinks, and
    # workload-3, whose metrics are dropped.
    beylaSources = {
      system.services = {
        shop.idr.telemetry.beyla = {
          enable = true;
          instrument = [{exe_path = "*/bin/shop";}];
        };
        workload-3.idr.telemetry.beyla = {
          enable = true;
          instrument = [
            {
              open_ports = "8080";
              name = "w3";
            }
          ];
        };
      };
    };
    instrumenting = machine "alloy-test" [
      collector
      sources
      dropRest
      beylaSources
      {
        system.services.alloy.idr.alloy.beyla = {
          settings.ebpf.wakeup_len = 100;
          goMemoryLimit = "100MiB";
        };
      }
    ];
    instrumented = instrumenting.system.services.alloy;
    beylaConfiguration = instrumenting.environment.etc."system-services/alloy/beyla.yaml".source;
    # prometheus.enrich, which Beyla's metrics take, is of public preview.
    ungated = machine "alloy-test" [
      collector
      sources
      dropRest
      beylaSources
      {system.services.alloy.idr.alloy.stabilityLevel = "generally-available";}
    ];
    beylaAbsent = config:
      !(config.systemd.services ? alloy-beyla)
      && !(lib.elem "beyla" config.system.services.alloy.idr.mesh.units)
      && !(config.environment.etc ? "system-services/alloy/beyla.yaml")
      && !(config.system.services.alloy.idr.alloy.components."otelcol.receiver.otlp" or {} ? beyla)
      && !(config.systemd.services.alloy.serviceConfig ? RuntimeDirectory);
    profilerAbsent = config:
      !(config.systemd.services ? alloy-ebpf)
      && config.system.services.alloy.idr.mesh.units == []
      && !(config.environment.etc ? "system-services/alloy/ebpf.alloy")
      && !(config.system.services.alloy.idr.alloy.components."pyroscope.receive_http" or {} ? ebpf);
  in {
    checks.alloy-evaluation = assert lib.elem "shop-first-certificate.service" certified.system.services.alloy.idr.telemetry.collector.inventory.sources.shop.units;
    assert builtins.deepSeq certified.system.services.alloy.idr.secrets-used true;
    assert lib.assertMsg (failed collecting == []) (lib.concatStringsSep "\n" (failed collecting));
    # Dashboards reach a Grafana by the routes: each input gets the data
    # sources that read the tenants that receive its signal of its source.
    assert collecting.system.services.alloy.idr.alloy.sinks.loki-beta.received.workload-1 == ["logs"] && !(collecting.system.services.alloy.idr.alloy.sinks.loki-alpha.received ? shop);
    assert let
      granted = grafanaDashboards {} {
        collector.config = collecting;
        alike.config = replica;
      };
      folder = lib.findFirst (uid: granted.folders.${uid}.title == "Shop") null (lib.attrNames granted.folders);
    in
      lib.attrNames granted.dashboards
      == ["idr-mesh-workloads" "shop-overview" "workload-1-journal"]
      # The mesh's dashboard, whose logs no tenant of this Grafana gets.
      && granted.dashboards.idr-mesh-workloads.inputs.logs.datasources == []
      && granted.dashboards.shop-overview.inputs
      == {
        metrics = {
          datasources = ["metrics"];
          optional = false;
          label = null;
        };
        logs = {
          datasources = ["logs-b"];
          optional = false;
          label = "Logs";
        };
      }
      && granted.dashboards.shop-overview.folder == folder
      && granted.folders.${folder} == {title = "Shop";}
      && granted.dashboards.shop-overview.constants == {source = "shop";}
      && granted.dashboards.shop-overview.sourcePath == "telemetry/shop/overview"
      && granted.dashboards.workload-1-journal.inputs.logs.datasources == ["logs-a" "logs-b"]
      && !(granted.dashboards.workload-1-journal ? folder);
    assert lib.attrNames (grafanaDashboards {exclude = ["shop/overview"];} {collector.config = collecting;}).dashboards == ["idr-mesh-workloads" "workload-1-journal"];
    assert lib.attrNames (grafanaDashboards {datasources.metrics = "metrics";} {collector.config = collecting;}).dashboards == ["idr-mesh-workloads" "shop-overview"];
    assert throws
    (grafanaDashboards {} {
      collector.config = collecting;
      apart.config = machine "alloy-apart" [collector sources dropRest {system.services.shop.idr.telemetry.dashboards.overview.folder = lib.mkForce "Elsewhere";}];
    }).dashboards;
    assert throws (grafanaDashboards {datasources.logs = "nowhere";} {collector.config = collecting;}).dashboards;
    assert let
      dashboard = source: {
        file = panelsOn ["metrics"];
        folder = null;
        sourceVariable = null;
        inputs.metrics = {
          inherit source;
          signal = "metrics";
          optional = false;
          label = null;
        };
      };
      fixture.config = {
        networking.hostName = "collector";
        system.services.alloy.idr = {
          alloy.sinks.metrics = {
            kind = "mimir";
            tenant = "production";
            received = {
              shop = ["metrics"];
              shop-api = ["metrics"];
            };
          };
          telemetry.collector.inventory.sources = {
            shop.dashboards.api-overview = dashboard "shop";
            shop-api.dashboards.overview = dashboard "shop-api";
          };
        };
      };
      other.config = lib.recursiveUpdate fixture.config {
        networking.hostName = "other";
        system.services.alloy.idr.alloy.sinks.metrics.tenant = "staging";
      };
    in
      throws (grafanaDashboards {datasources.metrics = "metrics";} {inherit fixture;}).dashboards
      && throws
      (grafanaDashboards {
        datasources.metrics = "metrics";
        exclude = ["shop/api-overview"];
      } {inherit fixture other;}).dashboards
      && lib.attrNames
      (grafanaDashboards {
        datasources.metrics = {
          sinks = "metrics";
          match.tenant = "production";
        };
        exclude = ["shop/api-overview"];
      } {inherit fixture other;}).dashboards
      == ["shop-api-overview"];
    # Per sink, whether or not anything goes to it.
    assert lib.all (id: chunks ? ${id}) [
      "loki.process.k_loki_alpha"
      "loki.write.k_loki_beta"
      "otelcol.exporter.otlphttp.k_loki_alpha"
      "prometheus.remote_write.${metricsLabel}"
      "otelcol.exporter.otlp.k_traces"
      "pyroscope.write.k_profiles"
      "pyroscope.write.k_profiles_b"
    ];
    assert lib.length (lib.attrNames (ofType "otelcol.storage.file")) == 4;
    assert lib.all (id: (ofType "otelcol.storage.file") ? ${id})
    (map (exporter: lib.removeSuffix ".handler" exporter.sending_queue.body.storage.code)
      (lib.attrValues components."otelcol.exporter.otlphttp" ++ lib.attrValues components."otelcol.exporter.otlp"));
    # The collector follows no redirect, and reads no more than 64 MiB of a
    # scrape.
    assert lib.all (chunk: count "\n  follow_redirects = false\n" chunk == 1 && count "\n  body_size_limit = \"64MiB\"\n" chunk == 1) (lib.attrValues (ofType "prometheus.scrape"));
    assert lib.all (chunk: count "\n  follow_redirects = false\n" chunk == 1) (lib.attrValues (ofType "pyroscope.scrape"));
    assert lib.all (chunk: let
      endpoints = count "\n  endpoint \\{\n" chunk;
    in
      endpoints >= 1 && count "\n    follow_redirects = false\n" chunk == endpoints)
    (lib.attrValues (ofType "loki.write" // ofType "prometheus.remote_write" // ofType "pyroscope.write"));
    assert lib.length (lib.attrNames (ofType "prometheus.scrape")) == 7;
    assert lib.attrNames (ofType "pyroscope.write") == ["pyroscope.write.k_profiles" "pyroscope.write.k_profiles__k_profiles_b" "pyroscope.write.k_profiles_b"];
    # A timeout above the interval would stop the collector when it starts.
    assert lib.all (chunk: let
      interval = secondsIn "scrape_interval" chunk;
      timeout = secondsIn "scrape_timeout" chunk;
    in
      interval == null || timeout <= interval)
    (lib.attrValues (ofType "prometheus.scrape"));
    assert secondsIn "scrape_timeout" chunks."prometheus.scrape.s_shop__app" == 5;
    assert secondsIn "scrape_timeout" chunks."prometheus.scrape.s_plain__app" == 10;
    # The journal readers keep exactly the sources routed to their sinks.
    assert keeps "k_loki_alpha"
    == {
      source_labels = ["source"];
      regex = "admin-session|audit|host|kernel|ssh|workload-1|workload-2";
      action = "keep";
    };
    assert (keeps "k_loki_beta").regex == "shop|workload-1|workload-3";
    assert components."loki.source.journal".k_loki_alpha.labels
    == {
      machine = "alloy-test";
      job = "journal";
    };
    assert components."loki.source.journal".k_loki_beta.max_age == "86400s";
    # Unit, template and transport tell the source.
    assert let
      rules = map (rule: rule.body) components."loki.relabel".k_loki_alpha.rule;
    in
      lib.take 5 rules
      == [
        {
          source_labels = ["__journal__systemd_unit"];
          target_label = "__unit";
        }
        {
          source_labels = ["__journal__systemd_cgroup" "__journal_unit"];
          regex = "/init\\.scope;(.+)";
          target_label = "__unit";
        }
        {
          target_label = "source";
          replacement = "unattributed";
        }
        {
          source_labels = ["__unit"];
          regex = ".+";
          target_label = "source";
          replacement = "host";
        }
        {
          source_labels = ["__journal__transport"];
          regex = "(kernel|audit)";
          target_label = "source";
        }
      ]
      && lib.elem {
        source_labels = ["__unit"];
        regex = "sshd@.+\\.service";
        target_label = "source";
        replacement = "ssh";
      }
      rules
      && lib.elem {
        source_labels = ["__unit"];
        regex = "sshd@.+\\.service";
        target_label = "unit";
        replacement = "sshd@.service";
      }
      rules
      && lib.elem {
        source_labels = ["__unit"];
        regex = "(sshd@admin\\.service)";
        target_label = "unit";
      }
      rules
      && lib.elem {
        source_labels = ["source"];
        regex = "ssh";
        target_label = "tier";
        replacement = "base";
      }
      rules
      # The exact claim comes after the template.
      && lib.length (lib.filter (rule: rule.replacement or null == "admin-session") (lib.drop (lib.lists.findFirstIndex (rule: rule.replacement or null == "ssh") null rules) rules)) == 1;
    assert chunks."loki.source.journal.k_loki_alpha" == "loki.source.journal \"k_loki_alpha\" {\n  forward_to = [loki.process.k_loki_alpha.receiver]\n  labels = {\"job\" = \"journal\", \"machine\" = \"alloy-test\"}\n  max_age = \"21600s\"\n  relabel_rules = loki.relabel.k_loki_alpha.rules";
    assert lib.assertMsg (failed containing == []) (lib.concatStringsSep "\n" (failed containing));
    assert let
      root = "/var/log/idr-containers";
      names = ["alloy-test" "db" "web"];
      pathOf = name: "${root}/${name}";
      conf = name: containing.environment.etc."nixos-containers/${name}.conf".text;
    in
      lib.all (name: withContainers.idr.telemetry.collector.inventory.sources."container-${name}".units == ["container@${name}.service"]) names
      && containing.fileSystems.${root}.device == root
      && lib.elem "nosymfollow" containing.fileSystems.${root}.options
      && lib.all (name:
        containing.systemd.tmpfiles.settings.idr-container-journals.${pathOf name}.d.group
        == "systemd-journal"
        && lib.hasInfix " --bind=${pathOf name}:/var/log/journal${lib.optionalString (name == "db") ":idmap"} --link-journal=no --uuid=" (conf name))
      names;
    assert lib.attrNames withContainers.idr.alloy.components."loki.source.journal"
    == ["c_alloy_test__k_loki_beta" "c_web__k_loki_alpha" "c_web__k_loki_beta" "k_loki_alpha" "k_loki_beta"];
    assert containerChunks."loki.source.journal.k_loki_alpha" == chunks."loki.source.journal.k_loki_alpha";
    assert containerChunks."loki.source.journal.c_web__k_loki_beta" == "loki.source.journal \"c_web__k_loki_beta\" {\n  forward_to = [loki.process.k_loki_beta.receiver]\n  labels = {\"environment\" = \"test\", \"job\" = \"container@web\", \"machine\" = \"alloy-test\", \"service_name\" = \"container-web\", \"source\" = \"container-web\"}\n  max_age = \"86400s\"\n  path = \"/var/log/idr-containers/web\"\n  relabel_rules = loki.relabel.containers.rules";
    assert map (rule: rule.body) withContainers.idr.alloy.components."loki.relabel".containers.rule
    == [
      {
        source_labels = ["__journal__systemd_unit"];
        target_label = "__unit";
      }
      {
        source_labels = ["__journal__systemd_cgroup" "__journal_unit"];
        regex = "/init\\.scope;(.+)";
        target_label = "__unit";
      }
      {
        source_labels = ["__unit"];
        target_label = "unit";
      }
      {
        source_labels = ["__journal_priority_keyword"];
        target_label = "level";
      }
      {
        source_labels = ["__journal__pid"];
        target_label = "pid";
      }
      {
        source_labels = ["__journal_syslog_identifier"];
        target_label = "syslog_identifier";
      }
    ];
    # The container's unit, and the processes in it, are its source's.
    assert let
      claim = label: {
        source_labels = [label];
        regex = "container@web\\.service";
        target_label = "source";
        replacement = "container-web";
      };
    in
      lib.elem (claim "__unit") (map (rule: rule.body) withContainers.idr.alloy.components."loki.relabel".k_loki_alpha.rule)
      && lib.elem (claim "unit") (map (rule: rule.body) withContainers.idr.alloy.components."pyroscope.relabel".ebpf__k_profiles.rule);
    # Identity of pulled metrics, files and profiles.
    assert components."prometheus.scrape".s_shop__app.targets
    == [
      {
        __address__ = inventory.sources.shop.metrics.app.address;
        __metrics_path__ = "/metrics";
        machine = "alloy-test";
        source = "shop";
        job = "shop";
        instance = "alloy-test";
        endpoint = "app";
        environment = "test";
        team = "shop";
      }
    ];
    assert components."prometheus.scrape".s_plain__app.targets
    == [
      {
        __address__ = inventory.sources.plain.metrics.app.address;
        __metrics_path__ = "/stats";
        machine = "alloy-test";
        source = "plain";
        job = "plain";
        instance = "alloy-test";
        endpoint = "app";
        environment = "test";
      }
    ];
    assert map (rule: rule.body) components."discovery.relabel".s_shop.rule
    == lib.mapAttrsToList (label: value: {
      target_label = label;
      replacement = value;
    }) {
      endpoint = "files";
      environment = "test";
      instance = "alloy-test";
      job = "shop";
      machine = "alloy-test";
      source = "shop";
      team = "shop";
    };
    assert components."prometheus.exporter.unix".s_shop.textfile.body.directory == "/run/idr-telemetry/files/shop";
    assert map (rule: (lib.findFirst (other: other.body.target_label == rule) null components."discovery.relabel".host.rule).body.replacement) ["source" "endpoint" "job"] == ["host" "node" "host"];
    assert map (rule: (lib.findFirst (other: other.body.target_label == rule) null components."discovery.relabel".alloy.rule).body.replacement) ["source" "endpoint"] == ["alloy" "alloy"];
    assert components."pyroscope.scrape".s_shop__cpu.targets
    == [
      {
        __address__ = inventory.sources.shop.profiles.cpu.address;
        service_name = "shop";
        machine = "alloy-test";
        source = "shop";
        job = "shop";
        instance = "alloy-test";
        environment = "test";
        team = "shop";
      }
    ];
    assert components."pyroscope.scrape".s_shop__cpu.forward_to == [(top.idr-lib.alloy.expr "pyroscope.write.k_profiles__k_profiles_b.receiver")];
    # The eBPF profiler takes its CPU profiles.
    assert components."pyroscope.scrape".s_shop__cpu.profiling_config.body."profile.process_cpu".body == {enabled = false;};
    assert !(unprofiling.system.services.alloy.idr.alloy.components."pyroscope.scrape".s_shop__cpu ? profiling_config);
    # Profiles that the program pushes: a receiver of the source's own at its
    # push address, whose relabelling stamps the identity.
    assert let
      expr = top.idr-lib.alloy.expr;
      receiver = components."pyroscope.receive_http".s_shop;
      host = lib.head (lib.splitString ":" inventory.sources.shop.otlp.grpc);
    in
      inventory.sources.shop.pyroscope
      == {address = "${host}:4040";}
      && receiver.http.body
      == {
        listen_address = host;
        listen_port = 4040;
      }
      && receiver.grpc.body == {listen_address = host;}
      && receiver.forward_to == [(expr "pyroscope.relabel.s_shop.receiver")]
      && components."pyroscope.relabel".s_shop.forward_to == [(expr "pyroscope.write.k_profiles__k_profiles_b.receiver")]
      && map (rule: rule.body) components."pyroscope.relabel".s_shop.rule
      == lib.mapAttrsToList (label: value: {
        target_label = label;
        replacement = value;
      }) {
        environment = "test";
        instance = "alloy-test";
        job = "shop";
        machine = "alloy-test";
        service_name = "shop";
        source = "shop";
        team = "shop";
      };
    # The eBPF profiler: a unit of the collector's workload, which runs as
    # root with the capabilities that profiling needs, beside the mesh's
    # bound, and whose journal is the collector's.
    assert let
      unit = collecting.systemd.services.alloy-ebpf;
      argv = lib.splitString " " unit.serviceConfig.ExecStart;
    in
      service.idr.alloy.ebpf.active
      && service.idr.mesh.units
      == ["ebpf"]
      && collecting.idr.telemetry.unitNamespaces."alloy-ebpf.service" == "/run/idr-mesh-netns/alloy/namespace"
      && unit.serviceConfig.NetworkNamespacePath == "/run/idr-mesh-netns/alloy/namespace"
      && unit.serviceConfig.User == "root"
      && !(unit.serviceConfig.DynamicUser or false)
      && unit.serviceConfig.CapabilityBoundingSet
      == [
        "CAP_BPF"
        "CAP_PERFMON"
        "CAP_SYS_PTRACE"
        "CAP_CHECKPOINT_RESTORE"
        "CAP_SYS_RESOURCE"
        "CAP_DAC_READ_SEARCH"
        "CAP_SYSLOG"
        "~CAP_NET_ADMIN CAP_NET_RAW CAP_SYS_ADMIN"
      ]
      && unit.serviceConfig.NoNewPrivileges
      && unit.serviceConfig.RestrictNamespaces
      && lib.all (unset: !(unit.serviceConfig ? ${unset})) ["ProtectKernelLogs" "ProcSubset" "ProtectProc" "ProtectKernelTunables"]
      && unit.serviceConfig.ReadOnlyPaths == ["/proc" "/sys"]
      && lib.elem "AF_NETLINK" unit.serviceConfig.RestrictAddressFamilies
      && lib.all (call: lib.elem call unit.serviceConfig.SystemCallFilter) ["@system-service" "bpf" "perf_event_open" "~process_vm_writev"]
      && lib.take 3 (lib.drop 1 argv) == ["run" "/etc/system-services/alloy/ebpf.alloy" "--storage.path=/run/alloy-ebpf"]
      && lib.elem "--server.http.listen-addr=127.0.0.1:9098" argv
      && lib.elem "--stability.level=generally-available" argv
      && unit.serviceConfig.RuntimeDirectory == "alloy-ebpf"
      && unit.serviceConfig.CacheDirectory == "alloy-ebpf"
      && unit.restartTriggers == [profilerConfiguration]
      && lib.elem "alloy-ebpf.service" inventory.sources.alloy.units;
    # The collector receives its profiles on loopback and hands them to a
    # relabelling per set of sinks, which tells the source of each process by
    # the journal's table, from its unit.
    assert let
      expr = top.idr-lib.alloy.expr;
      receiver = components."pyroscope.receive_http".ebpf;
      relabel = components."pyroscope.relabel".ebpf__k_profiles__k_profiles_b;
      rules = map (rule: rule.body) relabel.rule;
      journal = map (rule: rule.body) components."loki.relabel".k_loki_alpha.rule;
      claims = label: rules: map (rule: {inherit (rule) regex replacement;}) (lib.filter (rule: rule.source_labels or null == [label] && rule.target_label or null == "source" && rule.regex != ".+") rules);
    in
      receiver.http.body
      == {
        listen_address = "127.0.0.1";
        listen_port = 9097;
      }
      && receiver.grpc.body == {listen_address = "127.0.0.1";}
      && receiver.forward_to == [(expr "pyroscope.relabel.ebpf__k_profiles__k_profiles_b.receiver")]
      && relabel.forward_to == [(expr "pyroscope.write.k_profiles__k_profiles_b.receiver")]
      # Outside every unit, the kernel's; a unit of no source, the host's.
      && lib.take 2 rules
      == [
        {
          target_label = "source";
          replacement = "kernel";
        }
        {
          source_labels = ["unit"];
          regex = ".+";
          target_label = "source";
          replacement = "host";
        }
      ]
      && claims "unit" rules != []
      && claims "unit" rules == claims "__unit" journal
      && lib.elem {
        source_labels = ["source"];
        regex = "shop";
        action = "keep";
      }
      rules
      && lib.all (label: lib.elem label rules) [
        {
          source_labels = ["source"];
          target_label = "service_name";
        }
        {
          source_labels = ["source"];
          target_label = "job";
        }
        {
          target_label = "machine";
          replacement = "alloy-test";
        }
        {
          source_labels = ["source"];
          regex = "shop";
          target_label = "team";
          replacement = "shop";
        }
      ]
      && lib.last rules
      == {
        regex = "unit|app_name";
        action = "labeldrop";
      }
      # Its own metrics, as the collector's.
      && components."prometheus.scrape".ebpf.targets
      == [
        {
          __address__ = "127.0.0.1:9098";
          endpoint = "ebpf";
          machine = "alloy-test";
          source = "alloy";
          job = "alloy";
          instance = "alloy-test";
          environment = "test";
        }
      ];
    # Nothing of it while it is off, while no profiles reach a pyroscope
    # sink, as of the sources there or with no such sink, and in a container.
    assert profilerAbsent unprofiling && profilerAbsent unprofiled && profilerAbsent external && profilerAbsent contained;
    assert unprofiling.system.services.alloy.idr.alloy.components."pyroscope.receive_http" ? s_shop;
    assert lib.assertMsg (failed unprofiling == [] && failed unprofiled == []) (lib.concatStringsSep "\n" (failed unprofiling ++ failed unprofiled));
    # Beyla: a unit of the collector's workload as the profiler is, while a
    # source enables it and a route takes its spans or metrics, with the
    # packet socket that its socket filter needs. It restarts with the
    # collector, which draws the prefix of its instance IDs.
    assert beylaAbsent collecting && beylaAbsent contained && beylaAbsent external;
    assert lib.assertMsg (failed instrumenting == []) (lib.concatStringsSep "\n" (failed instrumenting));
    assert let
      unit = instrumenting.systemd.services.alloy-beyla;
      collector = instrumenting.systemd.services.alloy;
    in
      instrumented.idr.alloy.beyla.active
      && instrumented.idr.mesh.units
      == ["ebpf" "beyla"]
      && unit.serviceConfig.NetworkNamespacePath == "/run/idr-mesh-netns/alloy/namespace"
      && unit.serviceConfig.User == "root"
      # The mesh's bound leaves it CAP_NET_RAW.
      && instrumented.idr.network.keepCapabilities.services == {beyla = ["CAP_NET_RAW"];}
      && unit.serviceConfig.CapabilityBoundingSet
      == [
        "CAP_BPF"
        "CAP_PERFMON"
        "CAP_SYS_PTRACE"
        "CAP_CHECKPOINT_RESTORE"
        "CAP_SYS_RESOURCE"
        "CAP_DAC_READ_SEARCH"
        "CAP_NET_RAW"
        "~CAP_NET_ADMIN CAP_SYS_ADMIN"
      ]
      && lib.elem "AF_PACKET" unit.serviceConfig.RestrictAddressFamilies
      && unit.serviceConfig.ProtectKernelLogs
      && unit.serviceConfig.LogFilterPatterns == "~hostNamePIDDecorator"
      && unit.serviceConfig.ExecStart == "${lib.getExe instrumented.idr.alloy.beyla.package} -config /etc/system-services/alloy/beyla.yaml"
      && unit.serviceConfig.EnvironmentFile == "/run/alloy/beyla.env"
      && unit.environment.GOMEMLIMIT == "100MiB"
      && unit.environment.AWS_EC2_METADATA_DISABLED == "true"
      && unit.restartTriggers == [beylaConfiguration]
      && lib.all (lib.elem "alloy.service") [unit.after unit.requires unit.partOf]
      && collector.serviceConfig.RuntimeDirectory == "alloy"
      && lib.hasInfix "idr-alloy-beyla-prefix" (lib.last collector.serviceConfig.ExecStartPre)
      && lib.elem "alloy-beyla.service" instrumented.idr.telemetry.collector.inventory.sources.alloy.units;
    # Its configuration: the sources' selectors, the default settings with
    # the user's, and where it sends and serves what it records.
    assert builtins.fromJSON beylaConfiguration.text
    == {
      discovery = {
        instrument = [
          {exe_path = "*/bin/shop";}
          {
            name = "w3";
            open_ports = "8080";
          }
        ];
        exclude_otel_instrumented_services = false;
      };
      ebpf = {
        track_request_headers = true;
        maps_config.global_scale_factor = -2;
        wakeup_len = 100;
      };
      internal_metrics = {
        exporter = "prometheus";
        prometheus = {
          port = 9094;
          path = "/internal/metrics";
        };
      };
      otel_traces_export = {
        endpoint = "http://127.0.0.1:9095";
        protocol = "grpc";
      };
      prometheus_export = {
        port = 9094;
        path = "/metrics";
        exemplar_filter = "always_off";
      };
    };
    # The collector gives what Beyla records the unit of its process by the
    # PID behind the prefix, tells the source by the unit, as the journal's
    # reader does, and keeps per set of sinks the sources that enable Beyla
    # and send the signal there: workload-3's metrics stay out.
    assert let
      expr = top.idr-lib.alloy.expr;
      inherit (instrumented.idr.alloy) components;
      journal = map (rule: rule.body) components."loki.relabel".k_loki_alpha.rule;
      rules = map (rule: rule.body) components."prometheus.relabel".beyla__k_metrics.rule;
      statements = statementsOf components."otelcol.processor.transform".beyla.trace_statements;
      claims = label: rules: map (rule: {inherit (rule) regex replacement;}) (lib.filter (rule: rule.source_labels or null == [label] && rule.target_label or null == "source" && rule.regex != ".+") rules);
      prefix = "string.trim_prefix(local.file.beyla.content, \"BEYLA_HOSTNAME=\")";
    in
      components."local.file".beyla
      == {filename = "/run/alloy/beyla.env";}
      && components."discovery.relabel".beyla.targets == expr "discovery.relabel.units.output"
      && components."otelcol.receiver.otlp".beyla.grpc.body
      == {endpoint = "127.0.0.1:9095";}
      && !(components."otelcol.receiver.otlp".beyla ? http)
      && statementsOf components."otelcol.processor.transform".beyla_pid.trace_statements
      == [
        "delete_matching_keys(resource.attributes, \"^(?:ip|unit)$\")"
        (expr "\"merge_maps(resource.cache, ExtractPatterns(resource.attributes[\\\"service.instance.id\\\"], \\\"^\" + ${prefix} + \":(?P<pid>[0-9]+)$\\\"), \\\"upsert\\\")\"")
        "set(resource.attributes[\"ip\"], resource.cache[\"pid\"])"
      ]
      && components."otelcol.processor.discovery".beyla.targets == expr "discovery.relabel.beyla.output"
      && components."otelcol.processor.discovery".beyla.pod_associations == ["ip"]
      && components."otelcol.processor.transform".beyla.output.body.traces == [(expr "otelcol.processor.filter.beyla__k_traces.input")]
      && components."otelcol.processor.filter".beyla__k_traces.traces.body.span == ["resource.attributes[\"source\"] == nil or not IsMatch(resource.attributes[\"source\"], \"^(?:shop|workload-3)$\")"]
      && components."otelcol.processor.filter".beyla__k_traces.output.body.traces == [(expr "otelcol.processor.batch.k_traces.input")]
      && lib.take 6 statements
      == [
        "set(cache[\"unit\"], attributes[\"unit\"])"
        "set(cache[\"service.name\"], attributes[\"service.name\"])"
        "delete_matching_keys(attributes, \"^(?:ip|machine|source|unit|service\\\\.name|environment|team)$\")"
        "set(attributes[\"service.name\"], cache[\"service.name\"])"
        "set(attributes[\"host.name\"], \"alloy-test\")"
        "replace_pattern(attributes[\"service.instance.id\"], \"^[^:]*:\", \"alloy-test:\")"
      ]
      && lib.elem "set(attributes[\"source\"], \"shop\") where IsMatch(cache[\"unit\"], ${builtins.toJSON "^(?:${lib.concatMapStringsSep "|" lib.escapeRegex instrumented.idr.telemetry.collector.inventory.sources.shop.units})$"})" statements
      && lib.elem "set(attributes[\"team\"], \"shop\") where attributes[\"source\"] == \"shop\"" statements
      && lib.elem "set(attributes[\"machine\"], \"alloy-test\")" statements
      && components."discovery.relabel".beyla_instances.rule.body.replacement == expr "\"\" + ${prefix} + \":$1\""
      && components."prometheus.scrape".beyla_processes.targets == [{__address__ = "127.0.0.1:9094";}]
      && components."prometheus.scrape".beyla_processes.honor_labels
      && components."prometheus.enrich".beyla.targets == expr "discovery.relabel.beyla_instances.output"
      && components."prometheus.enrich".beyla.forward_to == [(expr "prometheus.relabel.beyla__k_metrics.receiver")]
      && components."prometheus.relabel".beyla__k_metrics.forward_to == [(expr "prometheus.remote_write.${metricsLabel}.receiver")]
      && claims "unit" rules != []
      && claims "unit" rules == claims "__unit" journal
      && lib.take 2 rules
      == [
        {
          source_labels = ["instance"];
          regex = "[^:]*:([0-9]+)";
          target_label = "instance";
          replacement = "alloy-test:$1";
        }
        {
          source_labels = ["host_name"];
          regex = ".+";
          target_label = "host_name";
          replacement = "alloy-test";
        }
      ]
      && lib.all (rule: lib.elem rule rules) [
        {
          source_labels = ["instance"];
          regex = "(.+)";
          target_label = "exported_instance";
        }
        {
          source_labels = ["source"];
          regex = "shop";
          action = "keep";
        }
        {
          target_label = "endpoint";
          replacement = "beyla";
        }
      ]
      && lib.last rules
      == {
        regex = "unit";
        action = "labeldrop";
      }
      && (lib.head components."prometheus.scrape".beyla.targets).__address__ == "127.0.0.1:9094"
      && components."prometheus.scrape".beyla.metrics_path == "/internal/metrics";
    # Pushed signals: the program's conflicting labels stay as exported_*.
    assert lib.take 2 (map (rule: rule.body) components."prometheus.relabel".s_shop.rule)
    == [
      {
        source_labels = ["job"];
        regex = "(.+)";
        target_label = "exported_job";
      }
      {
        source_labels = ["instance"];
        regex = "(.+)";
        target_label = "exported_instance";
      }
    ];
    assert let
      traces = statementsOf components."otelcol.processor.transform".s_shop.trace_statements;
      logs = statementsOf components."otelcol.processor.transform".s_shop.log_statements;
    in
      lib.all (statement: lib.elem statement traces && lib.elem statement logs) [
        "set(attributes[\"machine\"], \"alloy-test\")"
        "set(attributes[\"source\"], \"shop\")"
        "set(attributes[\"team\"], \"shop\")"
        "set(attributes[\"environment\"], \"test\")"
      ]
      && lib.take 4 traces
      == [
        "set(cache[\"service.name\"], attributes[\"service.name\"])"
        "delete_matching_keys(attributes, \"^(?:machine|source|environment|team|service\\\\.name)$\")"
        "set(attributes[\"service.name\"], cache[\"service.name\"])"
        "set(attributes[\"service.name\"], \"shop\") where attributes[\"service.name\"] == nil or IsMatch(attributes[\"service.name\"], \"^unknown_service(:|$)\")"
      ]
      && lib.take 2 (lib.reverseList logs) == ["set(attributes[\"service.name\"], \"shop\")" "set(attributes[\"service.name.sender\"], attributes[\"service.name\"]) where attributes[\"service.name\"] != nil"]
      # Before the stamps, the program's own attributes that could name a
      # label give way.
      && lib.head logs == "replace_all_patterns(attributes, \"key\", \"^[^.]+$\", \"$0.sender\")";
    assert !(components."otelcol.processor.transform".s_shop ? metric_statements);
    # Pushed metrics reach a mimir sink through Alloy's Prometheus pipeline
    # alone, and no scrape passes types on without an otlp sink that keeps
    # them.
    assert components."otelcol.receiver.otlp".s_shop.output.body.metrics == [(top.idr-lib.alloy.expr "otelcol.exporter.prometheus.s_shop.input")];
    assert !(components."otelcol.processor.transform".s_shop.output.body ? metrics);
    assert lib.all (chunk: !(lib.hasInfix "honor_metadata" chunk)) (lib.attrValues chunks);
    # The receiver takes what the source declares and a route sends somewhere.
    assert lib.attrNames components."otelcol.receiver.otlp".s_shop.output.body == ["logs" "metrics" "traces"];
    assert components."otelcol.receiver.otlp".s_shop.grpc.body.endpoint == inventory.sources.shop.otlp.grpc;
    assert lib.attrNames components."otelcol.receiver.otlp".s_workload_3.output.body == ["traces"];
    assert lib.attrNames components."otelcol.processor.transform".s_workload_3.output.body == ["traces"];
    assert !(components."otelcol.receiver.otlp" ? s_plain);
    assert components."otelcol.processor.transform".s_shop.output.body.logs == [(top.idr-lib.alloy.expr "otelcol.processor.batch.k_loki_beta.input")];
    # Nothing for the sources that no route takes, nor for the empty route.
    assert lib.attrNames chunks
    == lib.sort lib.lessThan (lib.attrNames (ofType "local.file")
      ++ lib.attrNames (ofType "otelcol.storage.file")
      ++ [
        "discovery.relabel.alloy"
        "discovery.relabel.host"
        "discovery.relabel.s_idr_mesh"
        "discovery.relabel.s_shop"
        "loki.process.k_loki_alpha"
        "loki.process.k_loki_beta"
        "loki.process.k_shop_logs"
        "loki.relabel.k_loki_alpha"
        "loki.relabel.k_loki_beta"
        "loki.source.journal.k_loki_alpha"
        "loki.source.journal.k_loki_beta"
        "loki.write.k_loki_alpha"
        "loki.write.k_loki_beta"
        "loki.write.k_shop_logs"
        "otelcol.exporter.otlp.k_traces"
        "otelcol.exporter.otlphttp.k_loki_alpha"
        "otelcol.exporter.otlphttp.k_loki_beta"
        "otelcol.exporter.otlphttp.k_shop_logs"
        "otelcol.exporter.prometheus.s_shop"
        "otelcol.processor.batch.k_loki_alpha"
        "otelcol.processor.batch.k_loki_beta"
        "otelcol.processor.batch.k_shop_logs"
        "otelcol.processor.batch.k_traces"
        "otelcol.processor.transform.s_shop"
        "otelcol.processor.transform.s_workload_3"
        "otelcol.receiver.otlp.s_shop"
        "otelcol.receiver.otlp.s_workload_3"
        "prometheus.exporter.self.alloy"
        "prometheus.exporter.unix.host"
        "prometheus.exporter.unix.s_idr_mesh"
        "prometheus.exporter.unix.s_shop"
        "prometheus.relabel.s_shop"
        "prometheus.remote_write.${metricsLabel}"
        "prometheus.remote_write.${shopMetricsLabel}"
        "prometheus.scrape.alloy"
        "prometheus.scrape.ebpf"
        "prometheus.scrape.host"
        "prometheus.scrape.s_idr_mesh__files"
        "prometheus.scrape.s_plain__app"
        "prometheus.scrape.s_shop__app"
        "prometheus.scrape.s_shop__files"
        "pyroscope.receive_http.ebpf"
        "pyroscope.receive_http.s_shop"
        "pyroscope.relabel.ebpf__k_profiles__k_profiles_b"
        "pyroscope.relabel.s_shop"
        "pyroscope.scrape.s_shop__cpu"
        "pyroscope.write.k_profiles"
        "pyroscope.write.k_profiles__k_profiles_b"
        "pyroscope.write.k_profiles_b"
      ]);
    # Sinks: the tenant, the buffer and the queue.
    assert components."loki.write".k_loki_beta.endpoint.body
    == {
      url = "http://${ids.loki-beta}.mesh:3100/loki/api/v1/push";
      tenant_id = "beta";
      follow_redirects = false;
      max_backoff_retries = 0;
      max_backoff_period = "1m";
    };
    assert components."prometheus.remote_write".${metricsLabel}.endpoint.body.headers == {"X-Scope-OrgID" = "anonymous";};
    assert components."prometheus.remote_write".${metricsLabel}.wal.body
    == {
      max_keepalive_time = "7500s";
      truncate_frequency = "3600s";
    };
    assert components."otelcol.exporter.otlp".k_traces.client.body.endpoint == "${ids.traces}.mesh:4317";
    assert components."otelcol.exporter.otlp".k_traces.sending_queue.body.queue_size == 64 * 1024 * 1024;
    assert components."otelcol.exporter.otlphttp".k_loki_beta.client.body.endpoint == "http://${ids.loki-beta}.mesh:3100/otlp";
    # The secret, read from its file on the machine.
    assert let
      files = lib.attrNames (ofType "local.file");
      secret = service.idr.secrets.token;
    in
      lib.length files
      == 1
      && lib.hasInfix "\n  filename = ${builtins.toJSON secret.path}\n  is_secret = true" chunks.${lib.head files}
      && lib.hasInfix "\n    bearer_token = ${lib.head files}.content\n" chunks."prometheus.remote_write.${metricsLabel}"
      && lib.elem secret.path (map (used: used.path) service.idr.secrets-used)
      && service.idr.secrets-reloads == [secret.reloadTarget];
    # The unit.
    assert let
      unit = collecting.systemd.services.alloy;
    in
      lib.elem "--stability.level=public-preview" service.process.argv
      && lib.elem "--storage.path=/var/lib/alloy" service.process.argv
      && lib.elem "/etc/system-services/alloy/config.alloy" service.process.argv
      && unit.serviceConfig.SupplementaryGroups == ["systemd-journal" "idr-telemetry" service.idr.secrets.token.group]
      && unit.serviceConfig.TimeoutStartSec == "infinity"
      && unit.serviceConfig.DynamicUser
      && lib.hasInfix "/-/reload" unit.serviceConfig.ExecReload
      && lib.elem configuration unit.reloadTriggers;
    assert service.idr.telemetry.collector.enable;
    assert lib.sort lib.lessThan (lib.attrNames service.idr.mesh.peers) == lib.sort lib.lessThan (lib.attrValues ids ++ [linkId]);
    # The sinks of the other cluster: the collector links to a sub-service of
    # its own there, which reaches them and forwards to them, and sends to
    # them at their usual address.
    assert let
      link = service.services.link-shop;
      routes = lib.sort lib.lessThan (lib.attrValues shopIds);
      ends = peer: {inherit (peer) etcd routes psk;};
    in
      service.idr.mesh.cluster
      == "main"
      && link.idr.mesh.id == linkId
      && link.idr.mesh.etcd == "shop"
      && link.idr.mesh.cluster == "shop"
      && link.idr.mesh.ipv6Prefix == shopPrefix
      && link.process.argv == []
      && collecting.systemd.services.alloy-link-shop.serviceConfig.Type == "oneshot"
      && collecting.systemd.services.alloy-link-shop.serviceConfig.DynamicUser
      && lib.attrNames link.idr.mesh.peers == lib.sort lib.lessThan ([alloyId] ++ routes)
      && ends link.idr.mesh.peers.${alloyId}
      == {
        etcd = "main";
        inherit routes;
        psk = null;
      }
      && (top.idr-lib.secretSourceOf link.idr.mesh.peers.${shopIds.metrics}.psk).exec == (psk "shop-metrics").exec
      && ends service.idr.mesh.peers.${linkId}
      == {
        etcd = "shop";
        inherit routes;
        psk = null;
      }
      && collecting.idr.network.namespaces.alloy.links.alloy-link-shop.channel != null
      && components."loki.write".k_shop_logs.endpoint.body.url == "http://${shopIds.logs}.mesh:3100/loki/api/v1/push"
      && components."prometheus.remote_write".${shopMetricsLabel}.endpoint.body.url == "http://${shopIds.metrics}.mesh:8080/api/v1/push"
      # The link is a source of its own.
      && lib.elem "alloy-link-shop.service" inventory.sources.alloy-link-shop.units;
    # The state outlasts a reset of the root, in a data directory or else.
    assert lib.any (entry: entry.directory == "/var/lib/private/alloy" && entry.mode == "0700") collecting.environment.persistence."/persist".directories;
    assert lib.all (entry: entry.directory != "/var/lib/private/alloy") stored.environment.persistence."/persist".directories;
    # What the backends get, on the collector's own machine and elsewhere.
    assert let
      logs = collecting.system.services.logs.idr;
    in
      logs.mesh.peers.${alloyId}.activeInbound
      == [
        {
          proto = "tcp";
          port = 3100;
        }
      ]
      && top.idr-lib.secretSourceOf logs.mesh.peers.${alloyId}.psk == top.idr-lib.secretSourceOf service.idr.mesh.peers.${ids.loki-beta}.psk
      && logs.loki.collectors.${alloyId}
      == {
        ports = [3100];
        buffers = [86400];
        labels = ["environment" "machine" "source" "team"];
      };
    assert collecting.system.services.tsdb.idr.mesh.peers.${alloyId}.activeInbound
    == [
      {
        proto = "tcp";
        port = 8080;
      }
    ];
    assert other.system.services.logs.idr.mesh.peers.${alloyId}.activeInbound
    == [
      {
        proto = "tcp";
        port = 3100;
      }
    ];
    assert failed other == [];
    # The backend of the other cluster takes the link as its peer.
    assert let
      shop = other.system.services.shop-logs.idr;
    in
      lib.attrNames shop.mesh.peers
      == [linkId]
      && shop.mesh.peers.${linkId}.activeInbound
      == [
        {
          proto = "tcp";
          port = 3100;
        }
      ]
      && top.idr-lib.secretSourceOf shop.mesh.peers.${linkId}.psk == top.idr-lib.secretSourceOf service.services.link-shop.idr.mesh.peers.${shopIds.logs}.psk
      && shop.loki.collectors.${alloyId}.ports == [3100];
    # Alert groups reach the rulers of the sinks that get the signal that
    # they query from their source, in the sink's tenant, with the source as
    # their namespace: logql groups follow the journal too.
    assert collecting.system.services.logs.idr.loki.rules
    == {
      beta = {
        shop.errors = errorsGroup "shop";
        workload-1.errors = errorsGroup "workload-1";
      };
    };
    assert other.system.services.logs.idr.loki.rules
    == {
      anonymous = {
        ssh.errors = errorsGroup "ssh";
        workload-1.errors = errorsGroup "workload-1";
      };
    };
    # A Mimir takes the promql groups of every machine; a group that
    # replicas declare alike is one. Workload-1's metrics, and so its group,
    # go nowhere.
    assert let
      tenant = ruler.system.services.tsdb.idr.mimir.rules.anonymous;
    in
      lib.attrNames ruler.system.services.tsdb.idr.mimir.rules
      == ["anonymous"]
      && lib.attrNames tenant == ["alloy" "host" "idr-mesh" "shop"]
      && map (rule: rule.alert) tenant.host.idr-collectors.rules == ["IdrHostCollectorFailed"]
      && map (rule: rule.alert) tenant.host.idr-filesystem.rules == ["IdrFilesystemInodesLow" "IdrFilesystemSpaceLow" "IdrFilesystemStatsUnavailable"]
      && map (rule: rule.alert) tenant.host.idr-io.rules == ["IdrHostIoPressure"]
      && map (rule: rule.alert) tenant.host.idr-memory.rules == ["IdrHostMemoryPressure" "IdrHostOomKill"]
      && map (rule: rule.alert) tenant.host.idr-zfs.rules == ["IdrZfsPoolUnhealthy"]
      && !(replica.system.services.alloy.idr.telemetry.collector.inventory.sources.host.alerts ? idr-zfs)
      && tenant.shop
      == {
        availability = {
          name = "availability";
          rules = [
            {
              alert = "ShopDown";
              expr = ''up{source="shop"} == 0'';
            }
          ];
        };
        latency = {
          name = "latency";
          rules = [
            {
              alert = "ShopSlow";
              expr = "shop_latency_seconds > 1";
            }
          ];
        };
      }
      # The collector's own group, on its own series but for the pull
      # endpoints of every source.
      && lib.attrNames tenant.alloy == ["idr-alloy" "idr-alloy-heartbeat-alloy-replica" "idr-alloy-heartbeat-alloy-test"]
      && lib.all (machine: let
        rule = lib.head tenant.alloy."idr-alloy-heartbeat-${machine}".rules;
      in
        rule.alert
        == "IdrAlloyCollectorMissing"
        && rule.expr == ''absent_over_time(up{source="alloy",machine="${machine}",endpoint="alloy"}[5m])''
        && rule.for == "5m") ["alloy-replica" "alloy-test"]
      && map (rule: rule.alert) tenant.alloy.idr-alloy.rules
      == [
        "IdrAlloyBeylaFrequentlyRestarted"
        "IdrAlloyComponentUnhealthy"
        "IdrAlloyConfigLoadFailed"
        "IdrAlloyJournalStalled"
        "IdrAlloyLogsDropped"
        "IdrAlloyLogsRetried"
        "IdrAlloyMetricsRefused"
        "IdrAlloyOtlpRefused"
        "IdrAlloyQueueFull"
        "IdrAlloyTargetDown"
      ]
      && lib.all (rule: rule.alert == "IdrAlloyTargetDown" || lib.hasInfix ''{source="alloy"'' rule.expr) tenant.alloy.idr-alloy.rules;
    assert failed ruler == [];
    assert let
      shared = ruler.system.services.tsdb.idr.mesh.peers.${alloyId}.psk;
    in
      shared.generation.generate.wireguard.psk && shared.source.rotationKey.key == "psk";
    # Mistakes.
    assert refuses elsewhere "The service with mesh ID 666666666666 in mesh fd00:1234:5678 imports idr.alloy.sinks.loki-alpha.module of the collector ${alloyId} on alloy-test, whose id is ${ids.loki-alpha}";
    assert refuses elsewhere "The service with mesh ID ${shopIds.logs} in mesh fd00:1234:5678 imports idr.alloy.sinks.shop-logs.module of the collector ${alloyId} on alloy-test, whose id is ${shopIds.logs} in mesh ${shopPrefix}.";
    assert refuses refused "send to sinks that idr.alloy.sinks does not declare: nowhere.";
    assert refuses refused "a sink takes only the signals of its kind, but metrics, of kind mimir, is sent logs.";
    assert !(refuses refused "source files-only declares logs");
    assert refuses refused "source workload-2 declares profiles, which reaches no sink";
    assert refuses refused "source workload-1 declares metrics or alert groups on them (unrouted), which reaches no sink";
    assert refuses refused "source workload-1 declares traces, which reaches no sink";
    assert refuses refused "by the metrics of the source idr-mesh, which must reach the sinks of the collector's own: short.";
    assert refuses refused "sinks with one mesh ID must share kind, psk and cluster, but loki-alpha and loki-gamma differ for ${ids.loki-alpha}; loki-beta and remote differ for ${ids.loki-beta}.";
    assert refuses refused "cluster must name a cluster of the machine's idr.mesh.etcd: remote.";
    assert refuses refused "cluster must be null for a sink in the collector's own cluster, main: home.";
    assert refuses refused "own must name another mesh service than the collector's own";
    assert refuses refused "buffer must be at least 1m: short";
    assert refuses refused "idr.telemetry.journal.stages: a stage's body is its arguments, or a list of attribute sets: stage.match.";
    assert refuses refused "idr.telemetry.journal.stages: stage.regex takes no labels_from_groups, which would change the labels of the entries.";
    assert refuses refused "loki.source.journal.k_loki_alpha, loki.process.j_loki_alpha must keep the generated forward_to and stage.match";
    assert refuses refused "idr.telemetry.journal.stages takes only stage.decolorize, stage.drop, stage.json, stage.logfmt, stage.luhn, stage.match, stage.multiline, stage.output, stage.regex, stage.replace, stage.template, stage.timestamp, each under its name: selector, stage.labels.";
    assert refuses refused "queueSize must not be 0: short";
    assert refuses refused "prometheus.scrape.s_shop_api__app of metrics app of source shop-api and metrics app of source shop_api";
    assert refuses refused "services.journald.settings.Journal.Storage must not be volatile";
    assert refuses refused "The eBPF profiler of the collector alloy reads the kernel's symbols, which boot.kernel.sysctl.\"kernel.kptr_restrict\" = 2 hides";
    assert refuses refused "idr.alloy of service alloy: port, and the ports of ebpf and of beyla while they run, must differ";
    assert refuses ungated "idr.alloy of service alloy: Beyla's metrics of shop need idr.alloy.stabilityLevel = \"public-preview\"";
    assert refuses contained "idr.alloy of service alloy collects nothing";
    assert throws unaddressed.system.services.alloy.idr.alloy.routes;
    # Backends outside the mesh: through the gateway's forward proxy, which
    # grants their hosts, with the credentials as files.
    assert lib.assertMsg (failed external == []) (lib.concatStringsSep "\n" (failed external));
    assert let
      proxy = outside.idr.envoy.gateways.outbound.egress;
    in
      lib.sort lib.lessThan proxy.forwardProxy.hostnames
      == ["logs.example.net" "metrics.example.net" "otlp.example.net"]
      && proxy.forwardProxy.allowHttp
      && proxy.forwardProxy.ports == [3100]
      && proxy.forwardProxy.url == "http://${gatewayId}.mesh:3128"
      && proxy.listeners == []
      # No mesh peer but the gateway, whose CA the collector trusts, and
      # loads when it starts.
      && lib.attrNames outside.idr.mesh.peers == [gatewayId]
      && outside.idr.mesh.peers.${gatewayId}.trust == ["ca"]
      # As the scrapes take honor_metadata when they start.
      && external.systemd.services.alloy.restartTriggers == [gatewayId "honor_metadata"]
      && collecting.systemd.services.alloy.restartTriggers == [];
    assert let
      grant = egress.system.services.egress.idr.forwardProxy.clients.${alloyId}."3128";
    in
      failed egress
      == []
      && grant.hostnames == ["logs.example.net" "metrics.example.net" "otlp.example.net"]
      && grant.allowHttp
      && grant.ports == [3100]
      && grant.tls;
    assert let
      password = outside.idr.secrets.cloud;
      token = outside.idr.alloy.sinks.cloud-logs.auth.bearer;
      proxy = {proxy_url = "http://${gatewayId}.mesh:3128";};
      queued = exporter: exporter.retry_on_failure.body == {max_elapsed_time = "0s";} && exporter.sending_queue.body.sizer == "bytes";
      files = lib.attrNames (lib.filterAttrs (id: _: lib.hasPrefix "local.file." id) outsideChunks);
      unit = external.systemd.services.alloy;
    in
      outsideComponents."otelcol.exporter.otlphttp".k_cloud.client.body
      == {
        endpoint = "https://otlp.example.net/otlp";
        headers = {};
        auth = top.idr-lib.alloy.expr "otelcol.auth.basic.k_cloud.handler";
      }
      // proxy
      && queued outsideComponents."otelcol.exporter.otlphttp".k_cloud
      && outsideComponents."otelcol.auth.basic".k_cloud.client_auth.body
      == {
        username = "123456";
        password_file = password.path;
      }
      && outsideComponents."otelcol.exporter.otlphttp".k_cloud_logs.client.body
      == {
        endpoint = "https://logs.example.net:3100/otlp";
        headers = {};
        auth = top.idr-lib.alloy.expr "otelcol.auth.bearer.k_cloud_logs.handler";
      }
      // proxy
      && outsideComponents."loki.write".k_cloud_logs.endpoint.body
      == {
        url = "https://logs.example.net:3100/loki/api/v1/push";
        follow_redirects = false;
        max_backoff_retries = 0;
        max_backoff_period = "1m";
        bearer_token_file = token.path;
      }
      // proxy
      && outsideComponents."prometheus.remote_write".${outside.idr.alloy.sinks.archive.destinationLabel}.endpoint.body
      == {
        url = "http://metrics.example.net/api/v1/write";
        headers = {};
        send_native_histograms = true;
        follow_redirects = false;
      }
      // proxy
      # The bearer token of the OTLP exporter, read by local.file.
      && files == ["local.file.secret_${builtins.substring 0 16 (builtins.hashString "sha256" token.path)}"]
      && lib.hasInfix "\n  filename = ${builtins.toJSON token.path}\n  is_secret = true" outsideChunks.${lib.head files}
      && lib.hasInfix "\n  token = ${lib.head files}.content" outsideChunks."otelcol.auth.bearer.k_cloud_logs"
      # Paths only.
      && !(lib.hasInfix "test-cloud-password" outsideRendered)
      && !(lib.hasInfix "test-logs-token" outsideRendered)
      && lib.all (secret: lib.elem secret.path (map (used: used.path) outside.idr.secrets-used)) [password token]
      && lib.sort lib.lessThan outside.idr.secrets-reloads == lib.sort lib.lessThan [password.reloadTarget token.reloadTarget]
      && lib.all (secret: lib.elem secret.group unit.serviceConfig.SupplementaryGroups) [password token];
    # An otlp sink takes the journal as OTLP logs, with the source as their
    # resource, scraped metrics as Alloy turns Prometheus metrics into OTLP,
    # and what programs push as they push it.
    assert let
      expr = top.idr-lib.alloy.expr;
      batch = expr "otelcol.processor.batch.k_cloud.input";
      cloud = expr "otelcol.receiver.prometheus.k_cloud.receiver";
      archive = expr "prometheus.remote_write.${outside.idr.alloy.sinks.archive.destinationLabel}.receiver";
      scrapes = outsideComponents."prometheus.scrape";
    in
      outsideComponents."loki.source.journal".k_cloud.forward_to
      == [(expr "loki.process.j_cloud.receiver")]
      && outsideComponents."loki.process".j_cloud.forward_to == [(expr "otelcol.receiver.loki.k_cloud.receiver")]
      && lib.sort lib.lessThan outsideComponents."otelcol.processor.groupbyattrs".k_cloud.keys == ["cost_center" "environment" "machine" "source" "team" "tier"]
      && outsideComponents."otelcol.processor.transform".k_cloud.output.body.logs == [batch]
      && outsideComponents."otelcol.receiver.prometheus".k_cloud.output.body.metrics == [batch]
      && outsideComponents."otelcol.processor.batch".k_cloud.output.body
      == lib.genAttrs ["logs" "metrics" "traces"] (_: [(expr "otelcol.exporter.otlphttp.k_cloud.input")])
      && lib.all (scrape: lib.last scrape.forward_to == cloud) (lib.attrValues scrapes)
      && scrapes.s_shop__app.forward_to == [archive cloud]
      && scrapes.s_shop__files.forward_to == [archive cloud]
      # Pushed metrics: to the otlp sink through the transform, to the mimir
      # sink through Alloy's Prometheus pipeline, each on its own.
      && outsideComponents."otelcol.receiver.otlp".s_shop.output.body.metrics == [(expr "otelcol.processor.transform.s_shop.input") (expr "otelcol.exporter.prometheus.s_shop.input")]
      && outsideComponents."prometheus.relabel".s_shop.forward_to == [archive]
      && outsideComponents."otelcol.processor.transform".s_shop.output.body
      == {
        logs = [batch (expr "otelcol.processor.batch.k_cloud_logs.input")];
        metrics = [batch];
        traces = [batch];
      }
      && outsideComponents."otelcol.receiver.otlp".s_workload_3.output.body.metrics == [(expr "otelcol.processor.transform.s_workload_3.input")]
      && !(outsideComponents."otelcol.exporter.prometheus" ? s_workload_3)
      && (lib.last outsideComponents."loki.relabel".k_cloud_logs.rule).body.regex == "shop"
      && lib.length (lib.filter (lib.hasPrefix "otelcol.storage.file.") (lib.attrNames outsideChunks)) == 2;
    assert lib.elem "delete_matching_keys(attributes, \"^(?:machine|source|cost[^A-Za-z0-9]+center|environment|team|service\\\\.name)$\")" (statementsOf outsideComponents."otelcol.processor.transform".s_shop.trace_statements);
    # The identity of pushed metrics for an otlp sink: what a mimir sink's
    # labels hold, on the data points and the resource.
    assert let
      stamps = [
        "set(attributes[\"cost_center\"], \"platform\")"
        "set(attributes[\"environment\"], \"test\")"
        "set(attributes[\"machine\"], \"alloy-external\")"
        "set(attributes[\"source\"], \"shop\")"
        "set(attributes[\"team\"], \"shop\")"
      ];
    in
      map (block: block.body) outsideComponents."otelcol.processor.transform".s_shop.metric_statements
      == [
        {
          context = "datapoint";
          statements =
            [
              "set(attributes[\"exported_job\"], resource.attributes[\"service.name\"]) where resource.attributes[\"service.name\"] != nil"
              "set(attributes[\"exported_job\"], Concat([resource.attributes[\"service.namespace\"], resource.attributes[\"service.name\"]], \"/\")) where resource.attributes[\"service.name\"] != nil and resource.attributes[\"service.namespace\"] != nil"
              "set(attributes[\"exported_instance\"], resource.attributes[\"service.instance.id\"]) where resource.attributes[\"service.instance.id\"] != nil"
              "set(attributes[\"exported_job\"], attributes[\"job\"]) where attributes[\"job\"] != nil"
              "set(attributes[\"exported_instance\"], attributes[\"instance\"]) where attributes[\"instance\"] != nil"
              "delete_matching_keys(attributes, \"^(?:job|instance|machine|source|cost[^A-Za-z0-9]+center|environment|team)$\")"
            ]
            ++ stamps;
        }
        {
          context = "resource";
          statements =
            ["delete_matching_keys(attributes, \"^(?:machine|source|cost[^A-Za-z0-9]+center|environment|team|service\\\\.name|service\\\\.instance\\\\.id|service\\\\.namespace)$\")"]
            ++ stamps
            ++ [
              "set(attributes[\"service.name\"], \"shop\")"
              "set(attributes[\"service.instance.id\"], \"alloy-external\")"
            ];
        }
      ];
    # Scraped metrics keep their types at the otlp sink: every scrape passes
    # them on, which Alloy permits at the experimental level only.
    assert lib.all (chunk: count "\n  honor_metadata = true\n" chunk == 1) (lib.attrValues (lib.filterAttrs (id: _: lib.hasPrefix "prometheus.scrape." id) outsideChunks));
    # The sources' stages, between each sink's readers and the sink's own
    # components, each held to its source's entries: also those of a source
    # whose journal the sink does not take.
    assert outsideChunks."loki.process.j_cloud_logs"
    == lib.concatStringsSep "\n" [
      "loki.process \"j_cloud_logs\" {"
      "  forward_to = [loki.process.k_cloud_logs.receiver]"
      "  stage.match {"
      "    selector = \"{source=\\\"host\\\"}\""
      "    stage.decolorize {"
      "    }"
      "  }"
      "  stage.match {"
      "    selector = \"{source=\\\"shop\\\"}\""
      "    stage.replace {"
      "      expression = \"token=(\\\\S+)\""
      "      replace = \"redacted\""
      "    }"
      "    stage.match {"
      "      selector = \"{unit=\\\"shop.service\\\"} |= \\\"probe\\\"\""
      "      stage.regex {"
      "        expression = \"status=(?P<status>[0-9]+)\""
      "      }"
      "      stage.drop {"
      "        source = \"status\""
      "        value = \"200\""
      "      }"
      "    }"
      "  }"
    ];
    assert lib.hasPrefix "loki.process \"j_cloud\" {\n  forward_to = [otelcol.receiver.loki.k_cloud.receiver]\n  stage.match {\n    selector = \"{source=\\\"host\\\"}\"\n    stage.decolorize {\n    }\n  }\n  stage.match {\n    selector = \"{source=\\\"shop\\\"}\"\n" outsideChunks."loki.process.j_cloud";
    assert lib.all (sink: lib.hasInfix "\n  forward_to = [loki.process.j_${sink}.receiver]\n" outsideChunks."loki.source.journal.k_${sink}") ["cloud" "cloud_logs"];
    # A machine whose sources declare none keeps its readers as they are.
    assert !(lib.any (lib.hasPrefix "loki.process.j_") (lib.attrNames chunks));
    assert lib.elem "--stability.level=experimental" outside.process.argv;
    assert refuses refused "keepMetricTypes is for sinks of kind otlp, as the others take scraped metrics as Prometheus does: short.";
    assert refuses refused "keepMetricTypes of neither, short needs idr.alloy.stabilityLevel = \"experimental\"";
    assert refuses elsewhere "The service with mesh ID 777777777777 in mesh fd00:1234:5678 imports idr.alloy.sinks.cloud.module of the collector ${alloyId} on alloy-external, whose backend is outside the mesh, at https://otlp.example.net/otlp: a sink with url has no module to import.";
    assert refuses refused "set either id, for a backend on the mesh, or url, for one outside it: both, neither.";
    assert refuses refused "a sink with id needs psk and tenant, and takes no egressGateway or auth, which are for a sink with url; one with url takes no psk or cluster: both, tunneled.";
    assert refuses refused "auth takes basic or bearer, not both: creds.";
    assert refuses refused "egressGateway must name an entry of the service's idr.envoy.gateways: creds names nowhere, tunneled names outbound.";
    assert refuses refused "both reaches its url directly, which needs a route in idr.network.links.physical.routes for TCP port 443; direct reaches its url directly, which needs a route in idr.network.links.physical.routes for TCP port 8443; exposed reaches its url directly, which needs a route in idr.network.links.physical.routes for TCP port 80. Or send it through an egress gateway, with egressGateway.";
    assert refuses refused "auth needs a url with https, as over http the credentials cross the internet unencrypted: exposed.";
      pkgs.runCommand "alloy-evaluation" {
        inherit configuration;
        # The eBPF profiler's, validated by Alloy too.
        profiler = profilerConfiguration;
        # Through a gateway, validated by Alloy too.
        outside = external.environment.etc."system-services/alloy/config.alloy".source;
        # With the readers of containers, validated by Alloy too.
        contained = containing.environment.etc."system-services/alloy/config.alloy".source;
        # Taking what Beyla records, validated by Alloy too.
        beyla = instrumenting.environment.etc."system-services/alloy/config.alloy".source;
        # The machine's alert groups, the collector's own with them, pass
        # their tools and tests.
        alerts = lib.filter (check: lib.hasPrefix "idr-telemetry-alerts-" check.name) collecting.system.checks;
        passthru = {inherit configuration profilerConfiguration beylaConfiguration instrumenting;};
      } "touch $out";
  };
}
