# The chart's node plugin, for a worker whose driver runs on the host.
$cfg[0] as $c |
(map(select(. != null))) as $objects |
($objects[] | select(.kind == "DaemonSet" and .metadata.name == $c.node) | .spec.template.spec) as $pod |
($pod.containers[] | select(any(.args[]?; IN("--nodeserver=true")))) as $plugin |
($plugin.env | map(select(.value != null) | {key: "$(\(.name))", value}) | from_entries) as $values |
def mounted($path):
  ($plugin.volumeMounts[] | select((.mountPath | rtrimstr("/")) == $path) | .name) as $name |
  $pod.volumes[] | select(.name == $name) | .configMap |
  .name as $map | .items as $items |
  ($objects[] | select(.kind == "ConfigMap" and .metadata.name == $map) | .data) as $data |
  if $items then [$items[] | {key: .path, value: $data[.key]}] | from_entries else $data end;
{
  # The host service supplies the Node name, the paths and the limit.
  arguments: [
    $plugin.args[]
    | select(test("^--(nodeid|endpoint|csi-addons-endpoint|pluginpath|stagingpath|pidlimit)=") | not)
    | reduce ($values | to_entries[]) as $v (.; split($v.key) | join($v.value))
  ],
  files: (
    {ceph: ([mounted("/etc/ceph")] | add), config: ([mounted("/etc/ceph-csi-config")] | add), kms: ([mounted("/etc/ceph-csi-encryption-kms-config")] | add // {})}
    | to_entries | map(.key as $d | .value | to_entries[] | {path: "\($d)/\(.key)", text: .value})
  )
} | if any(.arguments[]; test("[$][(]")) then error("Unresolved variable in the CSI node plugin's arguments") else . end
