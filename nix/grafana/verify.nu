# Starts Grafana with its configuration as the unit would, with the text
# `secret` in place of each credential, and fails unless it starts and every
# provisioned data source has its plugin: Grafana accepts a data source
# whose plugin it lacks without an error. With a bundle, the provisioner then
# applies it, which Grafana validates as it would on the machine.
def main [
  grafana: path # The grafana program
  home: path # Its share/grafana directory
  settings: path # grafana.ini
  datasources: path # The data sources' provisioning file
  credentials: string # The unit's credentials directory, as the files name it
  provision: path # The provisioner
  ...names: string # The credentials of Grafana and of the provisioner
  --bundle: path # What the provisioner applies
  --external-cache # The remote cache is a server of its own
] {
  let work = $env.PWD
  let local = $work | path join credentials
  mkdir $local
  for name in $names {
    "secret" | save ($local | path join $name)
  }
  open --raw $settings | str replace --all $credentials $local | save grafana.ini
  let localDatasources = $work | path join datasources.json
  open --raw $datasources | str replace --all $credentials $local | save $localDatasources
  ^$provision start $work
  if $bundle == null {
    # Check the plugins even when building grafana.ini alone.
    cp $localDatasources ($work | path join provisioning datasources idr.yaml)
  }

  # An administrator for the API, whom the configuration may not have.
  let user = "idr-verify"
  let port = 61300
  let overrides = [
    $"cfg:paths.data=($work)/data"
    $"cfg:paths.logs=($work)/data/log"
    $"cfg:paths.provisioning=($work)/provisioning"
    $"cfg:auth.jwt.jwk_set_file=($work)/provision/jwks.json"
    "cfg:server.http_addr=127.0.0.1"
    $"cfg:server.http_port=($port)"
    "cfg:security.disable_initial_admin_creation=false"
    $"cfg:security.admin_user=($user)"
    $"cfg:security.admin_password=($user)"
    "cfg:auth.basic.enabled=true"
    # Settings that would refuse the requests below: by their host, which is
    # not server.domain, or by their password.
    "cfg:server.enforce_domain=false"
    "cfg:server.serve_from_sub_path=false"
    "cfg:auth.disable_login=false"
    # A database of its own: the build reaches no other.
    "cfg:database.type=sqlite3"
    "cfg:database.url="
    "cfg:database.connection_string="
    "cfg:database.path=grafana.db"
    # Mesh peers and Redis are available only in the running service.
    "cfg:unified_alerting.ha_peers="
    "cfg:unified_alerting.ha_redis_address="
    "cfg:live.ha_engine="
    ...(if $external_cache { ["cfg:remote_cache.type=database"] } else { [] })
  ]
  let log = $work | path join grafana.log
  let job = job spawn {
    ^$grafana server --homepath $home --config grafana.ini ...$overrides o+e> $log
  }
  let url = $"http://127.0.0.1:($port)"
  loop {
    if (job list | where id == $job | is-empty) {
      print --stderr (open --raw $log)
      print --stderr "Grafana stopped before it answered: it refuses its configuration."
      exit 1
    }
    let answered = try { http get --max-time 1sec $"($url)/api/health" | ignore; true } catch { false }
    if $answered { break }
    sleep 500ms
  }

  if $bundle != null {
    let applied = do {
      (^$provision apply --bundle $bundle --url $url --key ($work | path join provision key)
        --credentials $local --datasources $localDatasources ($work | path join provisioning datasources idr.yaml)
        --generation 1 --once)
    } | complete
    if $applied.exit_code != 0 {
      job kill $job
      print --stderr $applied.stdout $applied.stderr
      print --stderr "Grafana refuses the declared resources."
      exit 1
    }

    # Receiver types define their own protected fields. Check the API's
    # redaction of the stand-ins against this Grafana version.
    let points = open --raw $bundle | from json | get contactPoints
    if ($points | is-not-empty) {
      let stored = http get --user $user --password $user $"($url)/api/v1/provisioning/contact-points"
      for point in $points {
        let actual = $stored | where uid == $point.uid | first
        for setting in ($point.settings | transpose key value) {
          if ($setting.value | describe | str starts-with "record") and ("__idr_secret" in $setting.value) and (($actual.settings | get -o $setting.key) != "[REDACTED]") {
            job kill $job
            error make {msg: $"Grafana does not redact ($setting.key) of receiver ($point.uid)."}
          }
        }
      }
    }
  }
  let datasources = http get --user $user --password $user $"($url)/api/datasources"
  let plugins = http get --user $user --password $user $"($url)/api/plugins?type=datasource" | get id
  job kill $job
  let missing = $datasources | where type not-in $plugins
  if ($missing | is-not-empty) {
    print --stderr $"Grafana has no plugin for the data sources ($missing | each {|datasource| $'($datasource.uid) of type ($datasource.type)' } | str join ', ')."
    exit 1
  }
}
