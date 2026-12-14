# Another unit can already be starting on the strength of the last success.
def main [marker: path] {
  if $env.SERVICE_RESULT != "success" { rm --force $marker }
}
