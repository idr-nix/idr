# Render at update time so callers get native objects without import from derivation.
def main [] {
  let objects = open --raw $env.COREDNS_TEMPLATE | from yaml
  let images = $objects | where kind == Deployment | each {|o|
    {($o.metadata.name): (lock-image $o.spec.template.spec.containers.0.image)}
  } | into record
  {version: 1, images: $images, objects: $objects} | to json --indent 2 | save -f nix/kubernetes-addons/release.json
}
