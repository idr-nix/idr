# `idr-rustfs-cli <service> <command> ...`: commands for the RustFS of a
# service on this machine, as root.
{
  lib,
  writers,
  util-linux,
  systemd,
}:
writers.writeNuBin "idr-rustfs-cli" {
  makeWrapperArgs = ["--prefix" "PATH" ":" (lib.makeBinPath [util-linux systemd])];
} ''
  # In the service's network and mount namespaces, with its view of the mesh.
  def --wrapped inside [service: string, ...command: string] {
    let pid = ^systemctl show --property=MainPID --value $"($service).service" | str trim
    if $pid == "0" {
      error make {msg: $"($service) does not run."}
    }
    exec nsenter --target $pid --mount --net ...$command
  }

  # Commands for the RustFS of a service on this machine:
  #
  #   rc <arguments>          RustFS's client as the root user; the alias
  #                           `rustfs` is this member, as in
  #                           `rc bucket list rustfs`
  #   pools                   the members' places and the instances that
  #                           wait, with those that this machine does not
  #                           reach
  #   retire <place>          empty the place of a member that is gone for
  #                           good, such as p1n2; the next new member takes it
  #   restart-check <seconds> wait until the cluster can do without this
  #                           member for a restart
  def --wrapped main [
    service: string # The RustFS service, as in system.services.
    command: string # rc, pools, retire or restart-check.
    ...arguments: string # The command's arguments.
  ] {
    let file = $"/etc/system-services/($service)/rustfs-cli.json"
    let cli = if ($file | path exists) { open $file } else { {} }
    if $cli.version? != 1 {
      error make {msg: $"($service) runs no RustFS on this machine."}
    }
    let declaration = $"/etc/system-services/($service)/rustfs.json"
    match $command {
      "rc" => {
        let secret = open --raw $cli.secretKey | str trim
        $env.RC_HOST_rustfs = $"http://($cli.accessKey | url encode --all):($secret | url encode --all)@[::1]:($cli.port)"
        # rc keeps a configuration directory: here in the service's own /tmp.
        $env.RC_CONFIG_DIR = "/tmp/idr-rustfs-cli"
        inside $service $cli.rc ...$arguments
      }
      "pools" => {
        exec $cli.program pools $declaration $cli.meshDirectory
      }
      "retire" => {
        if ($arguments | length) != 1 {
          error make {msg: "retire takes the place, such as p1n2."}
        }
        exec $cli.program retire $declaration $cli.meshDirectory $arguments.0
      }
      "restart-check" => {
        if ($arguments | length) != 1 {
          error make {msg: "restart-check takes the seconds to wait at most."}
        }
        inside $service $cli.program restart-check $declaration $arguments.0
      }
      _ => {
        error make {msg: $"($command) is none of rc, pools, retire and restart-check."}
      }
    }
  }
''
