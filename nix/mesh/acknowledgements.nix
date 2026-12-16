# The worker can signal completion, but only root can propose a change.
# Read the value and lease from Mesh and ignore the contents of the marker.
{
  lib,
  pkgs,
  serviceUnitName,
  services,
}: service: let
  mesh = service.idr.mesh;
  complete = pkgs.writers.writeNu "idr-mesh-acknowledge" ''
    def main [directory: path, service: string, key: string, lease: string, field: string, ...markers: path] {
      let saved = open ($directory | path join values $service $"($key).json")
      if $saved.version != 1 or $field not-in $saved.value { return }
      if not ($markers | any {|dir| $dir | path join ($saved.revision | into string) | path exists }) { return }
      let held = open ($directory | path join leases $"($lease).json")
      if $held.version != 1 or not $held.held or $held.until * 1_000_000_000 <= (date now | into int) { return }
      let draft = mktemp --tmpdir-path /var/lib/idr-mesh/drafts "acknowledge-XXXXXX"
      try {
        {replaces: $saved.revision, value: ($saved.value | reject $field)}
          | to json | ^${pkgs.coreutils}/bin/install -m 0640 -g idr-mesh /dev/stdin $draft
        mv --force $draft ($directory | path join proposals $"($key).json")
      } catch {|err|
        rm --force $draft
        error make {msg: $err.msg}
      }
    }
  '';
  entries = lib.mapAttrs' (key: ack: let
    worker = serviceUnitName service.systemd.unitName ack.unit;
    runtime = services.${worker}.serviceConfig.RuntimeDirectory or [];
    # RuntimeDirectory accepts several names and optional aliases after ':'.
    dirs = lib.filter (dir: dir != "") (lib.concatMap (lib.splitString " ") (lib.toList runtime));
    markers = map (dir: "/run/${lib.head (lib.splitString ":" dir)}/acknowledged/${key}") dirs;
    label = "idr.mesh.acknowledgements.${key} of ${service.systemd.unitName}";
  in
    lib.nameValuePair "acknowledge-${key}" {
      assertions = [
        {
          assertion = lib.elem key mesh.shared;
          message = "${label} needs a declared shared value of that name.";
        }
        {
          assertion = lib.elem ack.lease mesh.leases;
          message = "${label} needs the declared mesh lease ${ack.lease}.";
        }
        {
          assertion = service.systemd.services ? ${ack.unit} && markers != [];
          message = "${label} needs a worker ${worker}.service with a RuntimeDirectory.";
        }
      ];
      path = {
        wantedBy = ["${worker}.service"];
        partOf = ["${worker}.service"];
        pathConfig.PathChanged = markers;
      };
      service = {
        description = "Acknowledge ${key} for ${service.systemd.unitName}";
        serviceConfig = {
          Type = "oneshot";
          ExecStart = service.systemd.lib.escapeSystemdExecArgs ([complete mesh.sharedDirectory mesh.id key ack.lease ack.removeField] ++ markers);
        };
      };
    })
  mesh.acknowledgements;
in {
  assertions = lib.concatMap (entry: entry.assertions) (lib.attrValues entries);
  idr.preset.units = lib.mapAttrs (_: _: {enable = false;}) entries;
  systemd.paths = lib.mapAttrs (_: entry: entry.path) entries;
  systemd.services = lib.mapAttrs (_: entry: entry.service) entries;
}
