# Dex has no command that checks its configuration, but each start below stops
# at a known point unless the settings have an error. Neither needs a network.
def expect [dex: path, stop: string]: record -> nothing {
  to json --raw | save --force settings.json
  let result = with-env {
    DEX_CONFIG_DISALLOW_UNKNOWN_FIELDS: "true"
    DEX_EXPAND_ENV: "false"
    DEX_SESSIONS_ENABLED: "true"
  } { ^$dex serve settings.json | complete }
  let problems = $result.stderr | lines | where $it !~ '^time=|^\{"time"' | str join (char newline)
  if $problems !~ $stop {
    # The issuer is missing only here.
    let reasons = $problems | lines | where $it !~ 'no issuer specified in config file' | str join (char newline)
    print --stderr $"Dex refuses its settings: ($reasons)"
    exit 1
  }
}

def main [dex: path, samples: path] {
  let settings = open $samples
  # Dex reads every section before it misses the issuer.
  $settings | upsert issuer "" | expect $dex '^invalid Config:\n\t-\tno issuer specified in config file$'

  # Dex builds the whole server before it opens the first listener, for
  # telemetry, here on an address that no machine has.
  let sections = $settings
    | reject --optional grpc
    | upsert storage {type: "memory", config: {}}
    | upsert telemetry {http: "192.0.2.1:1"}
    | upsert connectors ($settings.connectors? | default [] | each {|c| $c | upsert type "mockCallback" | upsert config {} })
  if $sections.signer?.type? == "vault" { $sections | reject signer } else { $sections }
    | expect $dex '^listening \(telemetry\) on 192\.0\.2\.1:1: '
}
