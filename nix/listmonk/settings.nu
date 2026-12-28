# Like listmonk's PUT /api/settings/:key, update only named settings.
# The API masks passwords on reads and re-execs listmonk after each write.
# COPY keeps the JSON out of the SQL statement and the server's query log.
const update = r#'
BEGIN;
SET LOCAL statement_timeout = '30s';
CREATE TEMP TABLE requested (body text) ON COMMIT DROP;
COPY requested FROM STDIN;
%payload%
\.
WITH wanted AS (
  SELECT key, value
  FROM requested, jsonb_each(convert_from(decode(body, 'base64'), 'UTF8')::jsonb)
), result AS (
  SELECT CASE
    WHEN bool_or(s.key IS NULL) THEN 'missing'
    WHEN bool_and(s.value IS NOT DISTINCT FROM w.value) THEN 'unchanged'
    WHEN :reload AND EXISTS (SELECT FROM campaigns WHERE status = 'running') THEN 'busy'
    ELSE 'changed'
  END AS status
  FROM wanted w LEFT JOIN settings s USING (key)
), applied AS (
  UPDATE settings s SET value = w.value, updated_at = now()
  FROM wanted w, result r
  WHERE r.status = 'changed' AND w.key = s.key AND s.value IS DISTINCT FROM w.value
)
SELECT status FROM result;
COMMIT;
'#

def "main validate" [schema: path, file: path] {
  let keys = open --raw $schema | lines | parse --regex r#'^\s*\('(?<key>[a-z0-9_.]+)','# | get key
  for key in (open --raw $file | from json | columns) {
    if $key not-in $keys { error make {msg: $"Unknown listmonk setting: ($key)"} }
  }
}

def current [check: list<string>, --wait] {
  if ($check | is-empty) { return true }
  let deadline = (date now) + 1min
  loop {
    let result = run-external $check.0 ...($check | skip 1) "--json" | complete
    if $result.exit_code == 0 { return true }
    if $result.exit_code == 1 and ($result.stdout | from json | get generation) != null { return false }
    if not $wait or (date now) >= $deadline {
      error make {msg: "listmonk settings declaration is not available yet"}
    }
    sleep 1sec
  }
}

def main [plan: path, mode?: string] {
  let cfg = open --raw $plan | from json
  if ($cfg.render | is-empty) { return }
  let check = $cfg.check
  if ($check | is-not-empty) {
    let inputs = $cfg.inputs | each {|name| $env.CREDENTIALS_DIRECTORY | path join $name }
    ^$check.0 seal ($check | last) $check.2 ...$inputs
    if not (current $check --wait) { return }
  }
  postgres ($cfg.runtime | path join config.toml)
  run-external $cfg.render.0 ...($cfg.render | skip 1)
  let file = $cfg.render | last
  let body = open --raw $file | encode base64
  rm $file
  if not (current $check) { return }
  let reload = $mode == "reload"
  let result = $update | str replace '%payload%' $body | ^$cfg.psql -XwqAt -v ON_ERROR_STOP=1 -v $"reload=($reload)" --dbname $env.PG_EXTRA | complete
  if $result.exit_code != 0 { error make {msg: "listmonk failed to apply database settings"} }
  match ($result.stdout | str trim) {
    "changed" => { print changed }
    "unchanged" => {}
    "busy" => { error make {msg: "Pause running campaigns before changing listmonk settings"} }
    _ => { error make {msg: "A listmonk setting is missing from the database. Check the schema version."} }
  }
}
