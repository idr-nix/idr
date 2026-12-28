# The module prepends the constants `url` and `curl`.

# Jellyfin replaces the session of a returning device, so a fixed DeviceId
# keeps interrupted runs from accumulating tokens.
const identity = 'MediaBrowser Client="IDR", Device="IDR", DeviceId="idr-bootstrap", Version="1"'

def quoted []: string -> string {
  let escaped = $in | str replace --all '\' '\\' | str replace --all '"' '\"'
  $'"($escaped)"'
}

# Sends a GET, or a POST when there is a body. Everything that can hold a
# credential goes over stdin, and only the status goes to stderr.
def send [authorization: string, path: string, body?: any] {
  let json = if $body != null { {json: ($body | to json --raw)} } else { {} }
  let config = {url: $"($url)($path)", header: $"Authorization: ($authorization)"}
    | merge $json
    | items {|option, value| $"($option) = ($value | quoted)" }
    | str join (char nl)
  let response = $config
    | ^$curl -q --noproxy "*" --silent --fail --max-time 60 --write-out '%{stderr}%{http_code}' --config -
    | complete
  {
    ok: ($response.exit_code == 0)
    status: ($response.stderr | str trim)
    body: $response.stdout
  }
}

def api [authorization: string, path: string, body?: any] {
  let response = send $authorization $path $body
  if not $response.ok {
    error make {msg: $"Jellyfin request ($path) failed with HTTP status ($response.status)."}
  }
  if $response.body != "" {
    # Nushell's own parse error would quote the response, which can hold a token.
    try { $response.body | from json } catch {
      error make {msg: $"Jellyfin request ($path) returned invalid JSON."}
    }
  }
}

# The temporary startup server also answers, but never as Healthy. Jellyfin was
# Healthy just before each call, so a long wait means that it has exited, and
# systemd does not interrupt ExecStartPost when it does.
def wait-ready [] {
  let deadline = (date now) + 2min
  loop {
    if (send $identity "/health").body == "Healthy" {
      let info = send $identity "/System/Info/Public"
      if $info.ok { return ($info.body | from json) }
    }
    if (date now) > $deadline {
      error make {msg: "Jellyfin did not become ready within two minutes."}
    }
    sleep 500ms
  }
}

# Declared options win. Other options, metadata types and paths stay.
def merge-options [current: record, declared: record] {
  let types = $declared.TypeOptions? | default []
  let updated = $types | each {|type|
    $current.TypeOptions | where Type == $type.Type | append {} | first | merge $type
  }
  let kept = $current.TypeOptions | where Type not-in ($types | each {|type| $type.Type })
  $current | merge $declared | merge {
    PathInfos: $current.PathInfos
    TypeOptions: ($kept | append $updated)
  }
}

def reconcile [authorization: string, libraries: record] {
  let folders = api $authorization "/Library/VirtualFolders"
  mut scan = false

  for name in ($libraries | columns) {
    let library = $libraries | get $name
    let options = $library.options? | default {}
    # Jellyfin reports locations without a trailing slash.
    let paths = $library.paths | str trim --right --char "/" | uniq
    let existing = $folders | where Name == $name

    if ($existing | is-empty) {
      let query = {name: $name, collectionType: ($library.collectionType | default "")} | url build-query
      let path_infos = $paths | each {|path| {Path: $path} }
      api $authorization $"/Library/VirtualFolders?($query)" {
        LibraryOptions: ($options | merge {PathInfos: $path_infos})
      }
      $scan = true
      continue
    }

    let folder = $existing | first
    if $folder.CollectionType? != $library.collectionType {
      error make {msg: $"The library ($name) exists with another collection type. Change its declaration, or remove the library in Jellyfin first."}
    }

    if ($options | is-not-empty) {
      let merged = merge-options $folder.LibraryOptions $options
      if $merged != $folder.LibraryOptions {
        api $authorization "/Library/VirtualFolders/LibraryOptions" {
          Id: $folder.ItemId
          LibraryOptions: $merged
        }
      }
    }

    for path in ($paths | where {|path| $path not-in $folder.Locations }) {
      api $authorization "/Library/VirtualFolders/Paths" {Name: $name, PathInfo: {Path: $path}}
      $scan = true
    }
  }

  if $scan { api $authorization "/Library/Refresh" {} }
}

def main [] {
  let settings = open ($env.RUNTIME_DIRECTORY | path join settings.json) | select admin libraries
  let phase = open --raw ($env.RUNTIME_DIRECTORY | path join jellyfin-phase) | str trim

  let initial = not (wait-ready).StartupWizardCompleted
  if $initial and $phase != "bootstrap" {
    error make {msg: "Jellyfin's startup wizard is incomplete outside the bootstrap phase."}
  }
  # Without libraries to manage, a later start does not depend on the
  # initial password, which may have been changed in Jellyfin.
  if $phase != "bootstrap" and ($settings.libraries | is-empty) { return }

  let password = open --raw ($env.CREDENTIALS_DIRECTORY | path join admin)
    | decode utf-8
    | str replace --regex '[\r\n]+$' ''
  if ($password | str trim | is-empty) {
    error make {msg: "The Jellyfin administrator password is empty."}
  }

  if $initial {
    # Reading the first user creates it.
    api $identity "/Startup/User" | ignore
    let created = send $identity "/Startup/User" {Name: $settings.admin, Password: $password}
    # An interrupted run may have set the password, which gives 403. The
    # login below verifies it.
    if not $created.ok and $created.status != "403" {
      error make {msg: $"Jellyfin did not accept the initial administrator, HTTP status ($created.status)."}
    }
  }

  let login = send $identity "/Users/AuthenticateByName" {Username: $settings.admin, Pw: $password}
  # Failing here would restart a working server, and each retry counts towards
  # the account's lockout. Jellyfin answers 401 to a wrong name or password and
  # 403 to a disabled account. The prefix is the journal's warning level.
  if $phase == "serve" and $login.status in ["401" "403"] {
    print --stderr $"<4>Skipped the Jellyfin library setup: the administrator login was rejected with HTTP status ($login.status). Make the declared name and password match an enabled account in Jellyfin, then restart this service."
    return
  }
  if not $login.ok {
    error make {msg: $"Could not log in to Jellyfin as the administrator, HTTP status ($login.status). The declared name and password must match the account in Jellyfin."}
  }
  let session = try { $login.body | from json } catch {
    error make {msg: "Jellyfin's login response is invalid JSON."}
  }
  let authorization = $'($identity), Token="($session.AccessToken)"'

  # Keep only the message, so that no diagnostic shows a value.
  let failure = try {
    if not $session.User.Policy.IsAdministrator {
      error make {msg: "The declared Jellyfin administrator lacks the administrator permission."}
    }
    if $initial {
      api $authorization "/Startup/Complete" {}
      if not (wait-ready).StartupWizardCompleted {
        error make {msg: "Jellyfin did not complete its startup wizard."}
      }
    }
    # The bootstrap server stops right away, which would interrupt the scan
    # of a new library.
    if $phase != "bootstrap" { reconcile $authorization $settings.libraries }
    null
  } catch {|error| $error.msg }

  send $authorization "/Sessions/Logout" {} | ignore
  if $failure != null { error make {msg: $failure} }
}
