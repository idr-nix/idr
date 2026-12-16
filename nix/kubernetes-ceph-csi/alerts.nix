# Alerts about the volumes of one host service. A worker with
# isolation = "host" takes only IdrCsiKeyReplaced, and its log names no Pods.
{
  lib,
  source,
  logged ? true,
}: let
  scope = ''source="${source}"'';
  labels = {
    severity = "warning";
    machine = "m1";
  };
in {
  rules = {
    IdrCsiVolumeWaiting = {
      expr = ''time() - max by (machine) (idr_csi_waiting_since_seconds{${scope}}) > 120'';
      for = "1m";
      labels.severity = "warning";
      annotations.summary = "A Pod's volume in ${source} on {{ $labels.machine }} has waited more than two minutes for its ID range, so its containers cannot start.";
    };
    # While a call to the driver hangs, all that shows is that kubelet's
    # repeated requests are aborted.
    IdrCsiRequestsFailing = {
      expr = ''sum by (machine, operation) (increase(idr_csi_operations_total{${scope},result!="ok"}[10m])) > 0 unless sum by (machine, operation) (increase(idr_csi_operations_total{${scope},result="ok"}[10m])) > 0'';
      for = "10m";
      labels.severity = "warning";
      annotations.summary = "{{ $labels.operation }} requests of ${source} on {{ $labels.machine }} only fail.";
    };
    IdrCsiRequestsSlow = {
      expr = ''sum by (machine, operation) (rate(idr_csi_operation_seconds_total{${scope}}[15m])) / (sum by (machine, operation) (rate(idr_csi_operations_total{${scope}}[15m])) > 0) > 30'';
      for = "15m";
      labels.severity = "warning";
      annotations.summary = "{{ $labels.operation }} requests of ${source} on {{ $labels.machine }} take more than 30 seconds on average.";
    };
    # A regular rotation leaves the replaced key valid until the next one, so
    # the alert leaves the drain time. A rotation after a leak makes it
    # invalid at once; its guide has the operator move the Pods without
    # waiting for the alert.
    IdrCsiKeyReplaced = {
      expr = ''max by (machine, source, volume) (idr_csi_outdated_volumes{${scope}}) > 0'';
      for = "1d";
      labels.severity = "warning";
      annotations.summary = "The PersistentVolume {{ $labels.volume }} of ${source} on {{ $labels.machine }} is still mounted with a CephX key that was replaced. Stop the Pods on this worker that use it${lib.optionalString logged ", which the log of ${source} names,"} until it is unmounted: before the next rotation, or at once if the rotation replaced every key after a leak.";
    };
  };
  tests = let
    series = name: values: {
      series = ''${name}{${scope}, machine="m1"}'';
      inherit values;
    };
    operation = name: result: values: {
      series = ''${name}{${scope}, machine="m1", operation="Publish", result="${result}"}'';
      inherit values;
    };
    alert = alertname: eval_time: exp_alerts: {inherit alertname eval_time exp_alerts;};
    fires = summary: extra: [
      {
        exp_labels = labels // extra;
        exp_annotations = {inherit summary;};
      }
    ];
  in [
    {
      interval = "1m";
      input_series = [
        (series "idr_csi_waiting_since_seconds" "0x10 _x20")
        (operation "idr_csi_operations_total" "Internal" "0+1x40")
        (operation "idr_csi_operation_seconds_total" "Internal" "0+40x40")
      ];
      alert_rule_test = [
        (alert "IdrCsiVolumeWaiting" "2m" [])
        (alert "IdrCsiVolumeWaiting" "5m" (fires "A Pod's volume in ${source} on m1 has waited more than two minutes for its ID range, so its containers cannot start." {}))
        (alert "IdrCsiVolumeWaiting" "20m" [])
        (alert "IdrCsiRequestsFailing" "15m" (fires "Publish requests of ${source} on m1 only fail." {operation = "Publish";}))
        (alert "IdrCsiRequestsSlow" "30m" (fires "Publish requests of ${source} on m1 take more than 30 seconds on average." {operation = "Publish";}))
      ];
    }
    {
      interval = "1m";
      input_series = [
        (operation "idr_csi_operations_total" "Internal" "0+1x40")
        (operation "idr_csi_operations_total" "ok" "0+1x40")
        (operation "idr_csi_operation_seconds_total" "ok" "0+2x40")
      ];
      alert_rule_test = [(alert "IdrCsiRequestsFailing" "30m" []) (alert "IdrCsiRequestsSlow" "30m" [])];
    }
    {
      interval = "5m";
      input_series = [
        {
          series = ''idr_csi_outdated_volumes{${scope}, machine="m1", volume="pvc-1"}'';
          values = "_ 1x320 _x20";
        }
      ];
      alert_rule_test = [
        (alert "IdrCsiKeyReplaced" "23h" [])
        (alert "IdrCsiKeyReplaced" "25h" (fires "The PersistentVolume pvc-1 of ${source} on m1 is still mounted with a CephX key that was replaced. Stop the Pods on this worker that use it, which the log of ${source} names, until it is unmounted: before the next rotation, or at once if the rotation replaced every key after a leak." {
          inherit source;
          volume = "pvc-1";
        }))
        (alert "IdrCsiKeyReplaced" "28h" [])
      ];
    }
  ];
}
