# `idr-kumomta <service> <arguments>`: KumoMTA's kcli for a gateway on this
# machine, in its workload's network, where kumod takes administration on
# the loopback address.
{
  lib,
  writers,
  kumomta,
  systemd,
  util-linux,
}:
writers.writeNuBin "idr-kumomta" {
  makeWrapperArgs = ["--prefix" "PATH" ":" (lib.makeBinPath [kumomta systemd util-linux])];
} ''
  # Run kcli, as `queue-summary`, against the kumod of a gateway.
  def --wrapped main [
    service: string # The gateway's service, as in system.services.
    ...arguments: string # kcli's arguments.
  ] {
    let pid = systemctl show --property=MainPID --value -- $"($service).service" | str trim
    if $pid in ["", "0"] {
      error make {msg: $"KumoMTA service ($service) is not running."}
    }
    exec nsenter $"--target=($pid)" --net -- kcli --endpoint "http://[::1]:8000" ...$arguments
  }
''
