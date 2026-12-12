# Writes the version and the package of every platform of the newest release
# of Grafana's Pyroscope data source that admits Grafana $grafana_version, the
# one of idr's nixpkgs, as grafana.com publishes them.
def main [] {
  let plugin = "grafana-pyroscope-datasource"
  # Given the version, grafana.com marks the releases that admit it.
  let releases = http get --headers {grafana-version: $grafana_version} $"https://grafana.com/api/plugins/($plugin)/versions"
  | get items
  | where isCompatible? == true
  if ($releases | is-empty) {
    error make --unspanned {msg: $"grafana.com has no release of ($plugin) for Grafana ($grafana_version)."}
  }
  let release = $releases | first
  let packages = $release.packages | items {|platform, package|
    let url = if ($package.downloadUrl | str starts-with "/") {
      $"https://grafana.com($package.downloadUrl)"
    } else {
      $package.downloadUrl
    }
    # Some releases give only an MD5 sum.
    let sha256 = if ($package.sha256? | is-not-empty) {
      $package.sha256 | decode hex
    } else {
      http get --raw $url | hash sha256 --binary
    }
    [$platform {url: $url hash: $"sha256-($sha256 | encode base64)"}]
  } | into record
  {version: $release.version packages: $packages}
  | to json --indent 2
  | save --force ("nix/grafana/pyroscope-datasource/sources.json")
}
