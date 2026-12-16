# The alerts of one worker's Pod mesh manager. The mesh's own alerts cover the
# registration and readiness of each attachment.
source: let
  own = metric: labels: ''idr_pod_mesh_${metric}{source="${source}"${labels}}'';
  attaching = own "operations_total" '',phase="attach"'';
in {
  IdrPodMeshCredentialRefused = {
    expr = ''${own "credentials" '',result="failed"''} > 0'';
    annotations.summary = "{{ $value }} Pods of worker {{ $labels.worker }} on {{ $labels.machine }} did not accept a changed credential or CA bundle.";
  };
  IdrPodMeshCredentialPending = {
    expr = ''${own "credentials" '',result="waiting"''} > 0'';
    for = "2h";
    annotations.summary = "{{ $value }} credentials in Pods of worker {{ $labels.worker }} on {{ $labels.machine }} still wait for their turn. An earlier replica may have failed.";
  };
  IdrPodMeshAttachFailing = {
    expr = ''increase(${own "operations_total" '',phase="attach",result="error"''}[15m]) > 5'';
    for = "5m";
    annotations.summary = "Worker {{ $labels.worker }} on {{ $labels.machine }} refuses or fails to attach Pods to the mesh. Its journal names each reason.";
  };
  IdrPodMeshAttachSlow = {
    expr = ''sum by (worker, machine) (increase(${own "operation_seconds_total" '',phase="attach"''}[30m])) / sum by (worker, machine) (increase(${attaching}[30m])) > 30'';
    for = "10m";
    annotations.summary = "Pods of worker {{ $labels.worker }} on {{ $labels.machine }} wait {{ $value | humanizeDuration }} on average to join the mesh.";
  };
  IdrPodMeshWatchSilent = {
    expr = ''${own "watch_silence_seconds" ""} > 600'';
    annotations.summary = "Worker {{ $labels.worker }} on {{ $labels.machine }} has not heard of {{ $labels.resource }} from the API server for {{ $value | humanizeDuration }}. Withdrawn bindings do not take effect there.";
  };
}
