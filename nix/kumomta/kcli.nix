# `idr-kumomta <service> <arguments>`: KumoMTA's kcli for a gateway on this
# machine, in its workload's network, where kumod takes administration on
# the loopback address.
{
  lib,
  writers,
  kumomta,
  util-linux,
}:
writers.writeNuBin "idr-kumomta" {
  makeWrapperArgs = ["--prefix" "PATH" ":" (lib.makeBinPath [kumomta util-linux])];
} ''
  # Run kcli, as `queue-summary`, against the kumod of a gateway.
  def --wrapped main [
    service: string # The gateway's service, as in system.services.
    ...arguments: string # kcli's arguments.
  ] {
    exec nsenter $"--net=/run/idr-mesh-netns/($service)/namespace" kcli --endpoint "http://[::1]:8000" ...$arguments
  }
''
