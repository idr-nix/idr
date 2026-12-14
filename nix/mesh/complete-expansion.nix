# A workload can acknowledge a revision, but only root may propose a
# shared value. Read all its contents from the mesh, never from the job.
{
  pkgs,
  enabled,
  key,
  lease,
  runtime,
}: {
  config,
  lib,
  ...
}: let
  mesh = config.idr.mesh;
  unit = config.systemd.unitName;
  directory = (import ./paths.nix {inherit lib;}).shared unit mesh;
  complete = pkgs.writers.writeNu "complete-expansion" ''
    def main [directory: path, service: string, key: string, lease: string, runtime: path] {
      let saved = open ($directory | path join values $service $"($key).json")
      if $saved.version != 1 or $saved.value.rebalance? == null { return }
      if not ($runtime | path join balanced ($saved.revision | into string) | path exists) { return }
      let held = open ($directory | path join leases $"($lease).json")
      if $held.version != 1 or not $held.held or $held.until * 1_000_000_000 <= (date now | into int) { return }
      let draft = mktemp --tmpdir-path /var/lib/idr-mesh/drafts "expanded-XXXXXX"
      try {
        {replaces: $saved.revision, value: ($saved.value | reject rebalance)}
          | to json | ^${pkgs.coreutils}/bin/install -m 0640 -g idr-mesh /dev/stdin $draft
        mv --force $draft ($directory | path join proposals $"($key).json")
      } catch {|err|
        rm --force $draft
        error make {msg: $err.msg}
      }
    }
  '';
in {
  config = lib.mkIf enabled {
    idr.preset.units.expanded.enable = false;
    systemd.paths.expanded = {
      wantedBy = ["${unit}.service"];
      partOf = ["${unit}.service"];
      pathConfig.PathChanged = "${runtime}/balanced";
    };
    systemd.services.expanded = {
      description = "Acknowledge completed expansion of ${unit}";
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${complete} ${directory} ${mesh.id} ${key} ${lease} ${runtime}";
      };
    };
  };
}
