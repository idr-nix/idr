def property [unit: string, key: string] {
  ^systemctl show -p $key --value $unit | str trim
}

def main [file: path] {
  let cfg = open $file
  for service in [$cfg.unit $cfg.kubeletUnit $cfg.cniUnit $cfg.runtimeUnit $cfg.imagesReadyUnit] {
    let state = property $service ActiveState
    if $state in [inactive activating deactivating] {
      print --stderr $"Waiting for ($service)"
      exit 75
    }
    if $state == "failed" { error make {msg: $"($service) failed"} }
  }
  let cri = ^crictl --config=/dev/null $"--runtime-endpoint=unix://($cfg.socket)" $"--image-endpoint=($cfg.imageServiceEndpoint)" info | from json
  for condition in [RuntimeReady NetworkReady] {
    if not ($cri.status.conditions | any {|c| $c.type == $condition and $c.status == true}) {
      print --stderr $"Waiting for CRI ($condition)"
      exit 75
    }
  }
  let agent = ^($cfg.healthCheck.0) ...($cfg.healthCheck | skip) | complete
  if $agent.exit_code != 0 {
    let reason = $agent.stderr + $agent.stdout
    print --stderr $reason
    if $agent.exit_code == 1 and (
      ($reason | str contains 'daemon unreachable') or
      ($reason | str trim) == 'error in cilium: Not all probes executed at least once'
    ) { exit 75 }
    exit $agent.exit_code
  }
  let ns = property $cfg.kubeletUnit NetworkNamespacePath
  let args = if $ns == "" { [] } else { [$"--property=NetworkNamespacePath=($ns)"] }
  let slice = property $cfg.kubeletUnit Slice
  ^systemd-run --quiet --collect --wait --pipe --property=RuntimeMaxSec=60 $"--slice=($slice)" ...$args -- ...$cfg.serviceProbe
}
