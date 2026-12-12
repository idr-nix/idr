# `idr-rabbitmq <service> <program> ...`: one of RabbitMQ's programs for the
# broker of a service on this machine, in the service's network, with its
# node's name, cookie and host table.
{
  lib,
  writers,
  util-linux,
  systemd,
}:
writers.writeNuBin "idr-rabbitmq" {
  makeWrapperArgs = ["--prefix" "PATH" ":" (lib.makeBinPath [util-linux systemd])];
} ''
  const programs = ["rabbitmqctl" "rabbitmq-diagnostics" "rabbitmq-queues" "rabbitmq-streams" "rabbitmq-upgrade" "rabbitmq-plugins"]

  # Run a RabbitMQ program, such as `rabbitmqctl` or `rabbitmq-queues`, for the
  # broker of a service on this machine.
  def --wrapped main [
    service: string # The broker's service, as in system.services.
    program: string # The program.
    ...arguments: string # The program's arguments.
  ] {
    let file = $"/etc/system-services/($service)/rabbitmq-cli.json"
    let cli = if ($file | path exists) { open $file } else { {} }
    if $cli.version? != 1 {
      error make {msg: $"($service) runs no RabbitMQ broker on this machine."}
    }
    if $program not-in $programs {
      error make {msg: $"($program) is none of RabbitMQ's programs: ($programs | str join ', ')."}
    }
    load-env $cli.environment
    $env.RABBITMQ_NODENAME = open --raw ($env.HOME | path join node.env) | str trim | str replace "RABBITMQ_NODENAME=" ""
    # The broker's mount namespace carries its live mesh hosts file.
    let pid = ^systemctl show --property=MainPID --value $"($service).service" | str trim
    exec nsenter --target $pid --mount --net $"($cli.bin)/($program)" ...$arguments
  }
''
