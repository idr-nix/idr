{
  top,
  lib,
  machine,
  verification,
}: let
  inherit (top.self.modules) service;
  ceph = import ../../ceph/checks/common.nix {inherit top lib;};
  cluster = ceph.cluster {idr.ceph.cluster.mgr.modules = ["prometheus"];};
  scope = "aaaaaaaaaaaa";
  clusterId = "kQMBc5tiRbisTBRjHmF4FQ";
  sample = series: values: {inherit series values;};
  test = input_series: alert_rule_test: {
    inherit input_series alert_rule_test;
    interval = "1m";
  };
  at = eval_time: alertname: exp_alerts: {inherit eval_time alertname exp_alerts;};
  firing = labels: summary: [
    {
      exp_labels = labels;
      exp_annotations = {inherit summary;};
    }
  ];
  page.severity = "page";
  member = {
    source = "orders";
    machine = "m2";
  };
  broker = ''kafka_cluster="${clusterId}",endpoint="kafka"'';
  patroni = ''scope="${scope}",endpoint="patroni"'';
  mgr = ''source="storage",endpoint="mgr"'';
  gossip = ''source="notifier",endpoint="alertmanager"'';
  proxy = ''source="front",endpoint="beyla"'';

  monitored = machine [
    (lib.modules.importApply ./collector.nix {inherit top;})
    {
      system.services = {
        storage = ceph.service cluster ceph.daemons.alpha;
        orders = {
          imports = [service.postgresql];
          idr.mesh.id = scope;
          idr.postgresql.etcd.meshId = "bbbbbbbbbbbb";
        };
        events = {
          imports = [service.kafka];
          idr.mesh.id = "cccccccccccc";
          idr.kafka = {
            inherit clusterId;
            replicas = {
              enable = true;
              controllers = 3;
              psk.exec = "printf replicas";
            };
          };
        };
        lag = {
          imports = [service.kminion];
          idr.mesh.id = "dddddddddddd";
          idr.kminion = {
            maxConsumerLag = 100;
            settings.exporter.namespace = "shop";
            settings.kafka.brokers = ["localhost:9092"];
          };
        };
        notifier = {
          imports = [service.alertmanager];
          idr.mesh.id = "eeeeeeeeeeee";
          idr.alertmanager.replicas = {
            enable = true;
            minimumMembers = 3;
            psk.exec = "printf gossip";
          };
        };
        front = {
          imports = [service.envoy];
          idr.mesh.id = "ffffffffffff";
          idr.telemetry.beyla = {
            enable = true;
            instrument = [{exe_path = "*/bin/envoy";}];
          };
        };
      };
    }
    {
      system.services = {
        storage.idr.telemetry.alerts.idr-ceph = {
          rules.IdrCephHealthWarning.for = "3m";
          tests = [
            (test [
                (sample ''ceph_health_status{${mgr},machine="m1"}'' "1x4 stale")
                (sample ''ceph_health_status{${mgr},machine="m2"}'' "_ _ _ _ _ 2 2 2 0")
                (sample ''ceph_health_status{source="other",endpoint="mgr"}'' "2x20")
              ] [
                (at "3m" "IdrCephHealthWarning" (firing {source = "storage";} "Ceph storage reports HEALTH_WARN."))
                (at "7m" "IdrCephHealthError" (firing (page // {source = "storage";}) "Ceph storage reports HEALTH_ERR. Check the monitors, placement groups and OSDs."))
                (at "8m" "IdrCephHealthError" [])
                (at "8m" "IdrCephMetricsMissing" [])
                (at "19m" "IdrCephMetricsMissing" (firing {
                  source = "storage";
                  endpoint = "mgr";
                } "No Ceph manager for storage has reported cluster health for ten minutes."))
              ])
            (test [
                (sample ''ceph_osd_up{${mgr},ceph_daemon="osd.2"}'' "0x6 1")
                (sample ''ceph_cluster_total_used_raw_bytes{${mgr}}'' "80x16")
                (sample ''ceph_cluster_total_bytes{${mgr}}'' "100x16")
              ] [
                (at "5m" "IdrCephOsdDown" (firing (page
                  // {
                    source = "storage";
                    ceph_daemon = "osd.2";
                  }) "Ceph osd.2 is down in storage."))
                (at "7m" "IdrCephOsdDown" [])
                (at "15m" "IdrCephSpaceLow" (firing {source = "storage";} "Ceph storage is using 80% of raw capacity."))
              ])
          ];
        };
        orders.idr.telemetry.alerts.idr-postgresql.tests = [
          (test [
              (sample ''patroni_primary{${patroni},machine="m1"}'' "1 0 0 0 1")
              (sample ''patroni_primary{scope="other",endpoint="patroni"}'' "1x4")
            ] [
              (at "3m" "IdrPostgresqlPrimaryMissing" (firing (page // {inherit scope;}) "PostgreSQL cluster ${scope} reports 0 primaries."))
              (at "4m" "IdrPostgresqlPrimaryMissing" [])
            ])
          (test [
              (sample ''patroni_primary{${patroni},machine="m1"}'' "1x12")
              (sample ''patroni_xlog_location{${patroni},machine="m1"}'' "300000000x12")
              (sample ''patroni_replica{${patroni},source="orders",machine="m2"}'' "1x12")
              (sample ''patroni_xlog_replayed_location{${patroni},source="orders",machine="m2"}'' "0x10 300000000")
              (sample ''idr_postgresql_apply_failing{source="orders",machine="m2",endpoint="files"}'' "1x10 0")
            ] [
              (at "10m" "IdrPostgresqlReplicationBehind" (firing (member
                // {
                  endpoint = "patroni";
                  inherit scope;
                }) "PostgreSQL orders on m2 is more than 256 MiB behind the primary."))
              (at "11m" "IdrPostgresqlReplicationBehind" [])
              (at "10m" "IdrPostgresqlApplyFailed" (firing (member // {endpoint = "files";}) "PostgreSQL orders on m2 cannot apply its configuration, roles or databases."))
              (at "11m" "IdrPostgresqlApplyFailed" [])
            ])
        ];
        events.idr.telemetry.alerts.idr-kafka-events.tests = let
          labels.kafka_cluster = clusterId;
        in [
          (test [
              (sample ''kafka_server_raft_state{${broker},state="leader"}'' "_ _ _ _ 1x4")
              (sample ''kafka_server_raft_state{kafka_cluster="other",endpoint="kafka",state="leader"}'' "1x8")
              (sample ''kafka_server_replicamanager_value{${broker},name="UnderReplicatedPartitions"}'' "2x5 0")
              (sample ''kafka_controller_kafkacontroller_value{${broker},name="OfflinePartitionsCount"}'' "1x3 0")
            ] [
              (at "3m" "IdrKafkaLeaderMissing" (firing (page // labels) "Kafka ${clusterId} reports 0 KRaft leaders."))
              (at "4m" "IdrKafkaLeaderMissing" [])
              (at "5m" "IdrKafkaUnderReplicated" (firing labels "Kafka ${clusterId} has under-replicated partitions."))
              (at "6m" "IdrKafkaUnderReplicated" [])
              (at "2m" "IdrKafkaPartitionsOffline" (firing (page // labels) "Kafka ${clusterId} has offline partitions. Check the partition leaders and broker health."))
              (at "4m" "IdrKafkaPartitionsOffline" [])
            ])
        ];
        lag.idr.telemetry.alerts.idr-kminion.tests = [
          (test [
              (sample ''shop_kafka_consumer_group_topic_lag{source="lag",endpoint="kminion",machine="m1",group_id="billing",topic_name="orders"}'' "101x10 100")
            ] [
              (at "10m" "IdrKMinionConsumerBehind" (firing {
                source = "lag";
                endpoint = "kminion";
                machine = "m1";
                group_id = "billing";
                topic_name = "orders";
              } "KMinion lag on m1 reports consumer group billing is 101 messages behind on orders."))
              (at "11m" "IdrKMinionConsumerBehind" [])
            ])
        ];
        notifier.idr.telemetry.alerts.idr-alertmanager.tests = [
          (test [
              (sample ''alertmanager_cluster_members{${gossip},machine="m1"}'' "3x12")
              (sample ''alertmanager_cluster_members{${gossip},machine="m2"}'' "2x10 3")
              (sample ''alertmanager_notifications_failed_total{${gossip},integration="email"}'' "0 1x12")
            ] [
              (at "10m" "IdrAlertmanagerClusterSplit" (firing {source = "notifier";} "A replica of Alertmanager notifier sees only 2 members. Check gossip and peer connectivity."))
              (at "11m" "IdrAlertmanagerClusterSplit" [])
              (at "2m" "IdrAlertmanagerDeliveryFailed" (firing (page
                // {
                  source = "notifier";
                  integration = "email";
                }) "Alertmanager notifier failed to send notifications via email."))
              (at "12m" "IdrAlertmanagerDeliveryFailed" [])
            ])
        ];
        front.idr.telemetry.alerts.idr-envoy.tests = [
          (test [
              (sample ''http_server_request_duration_seconds_count{${proxy},machine="m1",http_response_status_code="503"}'' "0+3x20")
              (sample ''http_server_request_duration_seconds_count{${proxy},machine="m1",http_response_status_code="200"}'' "0+30x20")
              (sample ''http_server_request_duration_seconds_count{${proxy},machine="quiet",http_response_status_code="500"}'' "0+1x20")
            ] [
              (at "9m" "IdrEnvoyServerErrors" [])
              (at "16m" "IdrEnvoyServerErrors" (firing {
                machine = "m1";
                source = "front";
              } "Envoy front on m1 is returning sustained HTTP 5xx responses."))
            ])
        ];
      };
    }
  ];
  plain =
    (machine [
      {
        system.services = {
          store = ceph.service cluster ceph.daemons.gamma;
          database.imports = [service.postgresql];
          events = {
            imports = [service.kafka];
            idr.kafka.clusterId = clusterId;
          };
          front.imports = [service.envoy];
          lag.imports = [service.kminion];
          notifier.imports = [service.alertmanager];
        };
      }
    ]).system.services;
  rules = name: plain.${name}.idr.telemetry.alerts;
  checked = verification monitored "promql";
in
  assert !((rules "store") ? idr-ceph);
  assert !((rules "database").idr-postgresql.rules ? IdrPostgresqlPrimaryMissing);
  assert !((rules "events").idr-kafka-events.rules ? IdrKafkaLeaderMissing);
  assert !((rules "front") ? idr-envoy);
  assert !((rules "notifier").idr-alertmanager.rules ? IdrAlertmanagerClusterSplit);
  assert !((rules "lag").idr-kminion.rules ? IdrKMinionConsumerBehind);
  assert checked != null; checked
