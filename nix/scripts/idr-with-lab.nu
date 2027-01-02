# Runs a tool that takes --lab and changes lab files: with the tools, the
# generation plan and the SOPS policy of the project's lab flavour. Before
# that it brings the lab files up to date. Without a command it only does so.
use idr-common.nu [save-atomic lab-name lab-recipient following]
use idr-generate-secrets.nu [rotation-metadata]
use idr-sops-stage.nu [checked]

const policy_file = ".sops.lab.yaml"
const script_path = path self

# sops takes recipients from its arguments only when its policy has no
# creation rules. The project's own settings of the file formats stay.
def encrypt [file: string, recipients: list<string>] {
  let document = $in | to json
  let config = ^mktemp --tmpdir idr-lab-sops.XXXXXXXXXX | str trim
  let encrypted = try {
    if (".sops.yaml" | path exists) { open .sops.yaml | reject --optional creation_rules } else { {} } | to yaml | save --force $config
    with-env {SOPS_CONFIG: $config} {
      $document | ^sops encrypt --age ($recipients | str join ",") --filename-override $file
        | complete | checked $"Encrypting ($file)"
    }
  } finally {
    rm --force $config
  }
  mkdir ($file | path dirname)
  # Another shell that starts at the same time may have made the file.
  let candidate = $"($file).(random chars --length 8)"
  $encrypted | save $candidate
  ^mv --no-clobber -- $candidate $file
  if ($candidate | path exists) {
    rm $candidate
  } else {
    ^git add -- $file
    print --stderr $"Created ($file)"
  }
}

def ssh-key [] {
  ^idr-generate-ssh-key | complete | checked "Generating an SSH key" | from json
}

# The lab flavour reads each machine's public keys from its lab file during
# evaluation, so machine keys come first and need nothing from it. A file
# starts with everyone's key and the machine's own as its recipients; the lab
# flavour's policy adds the others.
def create-machine-keys [machine: record] {
  let disk_key = if $machine.diskKey == null { {} } else {
    let key = random chars --length 64
    {$machine.diskKey.key: $key, $"($machine.diskKey.key)_hash_unencrypted": ($key | hash sha256)}
  }
  if not ($machine.secrets | path exists) {
    let host = ssh-key
    let initrd = ssh-key
    let password = random chars --length 64
    let recipient = $host.public | ^ssh-to-age | complete | checked "Deriving the machine's age recipient" | str trim
    {
      initrd_ssh_host_ed25519_key: $initrd.private
      initrd_ssh_host_ed25519_key_pub_unencrypted: $initrd.public
      root_password: $password
      root_password_hash_unencrypted: ($password | ^mkpasswd --stdin | complete | checked "Hashing the root password" | str trim)
      ssh_host_ed25519_key: $host.private
      ssh_host_ed25519_key_age_pub_unencrypted: $recipient
      ssh_host_ed25519_key_pub_unencrypted: $host.public
    } | merge (if $machine.diskKey.file? == $machine.secrets { $disk_key } else { {} })
      | encrypt $machine.secrets [(lab-recipient) $recipient]
  }
  if $machine.diskKey != null and not ($machine.diskKey.file | path exists) {
    $disk_key | encrypt $machine.diskKey.file [(lab-recipient) (open $machine.secrets | get ssh_host_ed25519_key_age_pub_unencrypted)]
  }
}

# The lab flavour is also evaluated with the public halves of what the
# project generates: keys, certificate authorities and certificates. A
# module may name or shape what it declares by one. The project's own plan
# knows these without the lab flavour, whose plan makes everything else.
def create-public-halves [plan: any, root: record, data: path] {
  if $plan == null { return }
  let rules = open --raw $plan | from json
    | where {|rule|
      let generate = $rule.generate? | default {}
      (($generate.ssh? != null) or ($generate.nixSigningKey? != null) or ($generate.ca? != null)
        or ($generate.certificate? != null) or ($generate.acme? != null)
        or ($generate.wireguard? != null and not ($generate.wireguard.psk? | default false)))
    }
    | where {|rule| ($rule.file | lab-name) != $rule.file }
    | each {|rule|
      # An authority is named as its field is.
      let generate = [ca certificate] | reduce --fold $rule.generate {|kind, generate|
        if ($generate | get --optional $kind | get --optional issuer) == null { $generate } else {
          $generate | update $kind {|it| $it | get $kind | update issuer {|settings| $settings.issuer | lab-name } }
        }
      }
      $rule | update file ($rule.file | lab-name) | update generate $generate | reject --optional meshAccess
    }
  let missing = $rules | where {|rule|
    let present = if ($rule.file | path exists) { open $rule.file | columns } else { [] }
    # A certificate has several fields, which begin as its name does.
    $rule.key not-in $present and not ($present | any {|name| $name | str starts-with $"($rule.key)_" })
  }
  if ($missing | is-empty) { return }
  # Until the lab flavour gives its policy, a new lab file is for everyone alone.
  if not ($policy_file | path exists) {
    if (".sops.yaml" | path exists) { open .sops.yaml | reject --optional creation_rules } else { {} }
      | insert creation_rules [{path_regex: '\.lab\.(json|yaml|bin)$', age: [(lab-recipient)]}]
      | to yaml | save-atomic $policy_file
  }
  let certificates = $rules | reduce --fold {} {|rule, all|
    let authority = $rule.generate.ca? != null
    let settings = [ca certificate acme] | each {|kind| $rule.generate | get --optional $kind } | compact | get --optional 0
    if $settings == null { $all } else {
      $all | insert $"($rule.file)#($rule.key)" ({
        ca: $authority
        private: ($rule.generate.acme? == null)
        name: $rule.key
        sopsFile: $rule.file
        next: $rule.next
        rotate: $rule.rotate
        blocked: $rule.blocked
      } | merge $settings)
    }
  }
  let directory = ^mktemp --directory --tmpdir idr-lab-public.XXXXXXXXXX | str trim
  try {
    $rules | to json | save ($directory | path join "rules.json")
    $certificates | to json | save ($directory | path join "certificates.json")
    let variables = {
      IDR_LAB: "1"
      IDR_LAB_FOLLOW: ""
      IDR_GENERATORS_FILE: ($directory | path join "rules.json")
      IDR_CERTS_FILE: ($directory | path join "certificates.json")
      # The lab root issues what a provider issues for the machines.
      IDR_LAB_ROOT_CERTIFICATE: $root.certificate
      IDR_LAB_ROOT_KEY: $root.key
      PRJ_DATA_DIR: $data
      SOPS_CONFIG: ($env.PRJ_ROOT | path join $policy_file)
    }
    with-env $variables { ^idr-rotate-keys --initialize }
  } finally {
    rm --recursive --force $directory
  }
}

# What tells that the lab files are behind, without an evaluation: a machine
# without its files, a field that a machine reads or the project declares or
# generates and its lab file lacks, and a change of the project's own policy
# or of the team, which the recipients of lab files follow.
def state [inventory: record, plan: any, team: string] {
  let files = $inventory.machines | each {|machine|
    [$machine.secrets] | append (if $machine.diskKey != null { [$machine.diskKey.file] } else { [] })
  } | flatten | where {|file| not ($file | path exists) }
  # A generator names its field or, for a certificate, the start of several.
  let generated = if $plan == null { [] } else { open --raw $plan | from json }
    | each {|rule| {file: ($rule.file | str replace --regex '\.enc\.([^.]+)$' '.lab.$1'), key: $rule.key, start: true} }
  let fields = $inventory.machines | get fields | flatten | append $inventory.fields | insert start false | append $generated | uniq
    | group-by file | transpose file fields | each {|group|
      let present = if ($group.file | path exists) { open $group.file | columns } else { [] }
      $group.fields | where {|field|
        $field.key not-in $present and not ($field.start and ($present | any {|name| $name | str starts-with $"($field.key)_" }))
      } | each {|field| $"($field.file)#($field.key)" }
    } | flatten | uniq
  {
    version: 1
    missing: ($files | append $fields | sort)
    policy: (if (".sops.yaml" | path exists) { open --raw .sops.yaml | hash sha256 } else { "" })
    # What the project signs for its machines, such as their access to a
    # mesh, is in its rules, and the lab values are signed anew with it.
    plan: (if $plan == null { "" } else { open --raw $plan | hash sha256 })
    # The project's own policy does not name a member's lab keys.
    team: $team
  }
}

# The lab values that no value of the project's own brings along when it is
# replaced: those of secrets that only lab.generate generates.
def own [environment: record, plan: any] {
  let covered = if $plan == null { [] } else { open --raw $plan | from json }
    | each {|rule| $"($rule.file)#($rule.key)" | lab-name }
  let rules = if "IDR_GENERATORS_FILE" in $environment.env { open --raw $environment.env.IDR_GENERATORS_FILE | from json } else { [] }
  # A certificate has dates of its own kind, and runs out also when its key
  # is kept.
  let certificate = {|rule| [ca certificate acme] | any {|kind| ($rule.generate | get --optional $kind) != null } }
  $rules
    | where {|rule| ($rule.rotate != null or (do $certificate $rule)) and not ($rule.written? | default false) and $"($rule.file)#($rule.key)" not-in $covered }
    | each {|rule| {
      file: $rule.file
      key: $rule.key
      interval: ($rule.rotate | default {} | get --optional interval)
      certificate: (do $certificate $rule)
    } }
}

def own-due [rules: list] {
  let now = date now | format date "%s" | into int
  $rules | any {|rule|
    if $rule.certificate or not ($rule.file | path exists) { return true }
    let saved = open $rule.file
    let metadata = rotation-metadata $saved $rule.key
    if $rule.key not-in $saved or $metadata == null { return true }
    ($now - ($metadata.modified_ts | into int)) * 1sec >= ($rule.interval | default $metadata.interval | into duration)
  }
}

def --wrapped main [inventory_file: path, ...command: string] {
  if ($env.IDR_LAB? | default "") != "" {
    error make {msg: "This command already runs for lab machines."}
  }
  let if_behind = ($command | get -o 0) == "--if-behind"
  if not ($env.PRJ_ROOT | path exists) or (ls --directory --long $env.PRJ_ROOT | first | get readonly) {
    if $if_behind { return }
    error make {msg: "The project directory is not writable."}
  }
  cd $env.PRJ_ROOT
  let inventory = open $inventory_file
  # The project's own plan and team: the lab flavour's replace them in the
  # environment.
  let plan = $env.IDR_GENERATORS_FILE?
  let team = $env.IDR_TEAM_JSON_FILE? | default ""
  let data = $env.PRJ_DATA_DIR | path expand | path join "lab"
  let seen = $data | path join "state.json"
  # One run at a time: the policy that a run evaluates is behind once
  # another has replaced a machine's key, and would give the files their
  # earlier recipients. A start of the shell leaves the files to the run
  # that has them.
  if ($env.IDR_WITH_LAB_INTERNAL_LOCKED? | default "") != $env.PRJ_ROOT {
    mkdir $data
    $env.IDR_WITH_LAB_INTERNAL_LOCKED = $env.PRJ_ROOT
    (exec flock --close ...(if $if_behind { [--nonblock --conflict-exit-code 0] } else { [] }) ($data | path join ".idr-lab.lock")
      $nu.current-exe -n --no-std-lib --no-history $script_path $inventory_file ...$command)
  }
  hide-env IDR_WITH_LAB_INTERNAL_LOCKED
  if not $if_behind {
    # A run that follows one that replaced nothing has only to rotate what
    # is due of the values that the last run here found to be the lab's own.
    if (following) and (open --raw $env.IDR_LAB_FOLLOW | from json | is-empty) {
      let rules = if ($seen | path exists) { open $seen | get --optional own }
      if $rules != null and not (own-due $rules) { return }
    }
    bring-up-to-date $inventory $plan $team $data $seen $command
    return
  }
  # A failure is not tried again at every start, but when the project changes.
  let project = $env.DEVSHELL_DIR? | default ""
  let now = state $inventory $plan $team
  let before = if ($seen | path exists) { open $seen } else { null }
  if $before == null and ($now.missing | is-empty) {
    mkdir $data
    $now | to json | save-atomic $seen
    return
  }
  if $before != null and $now == ($before | reject --optional failed own) and ($before.failed? | default $project) == $project { return }
  print --stderr "Bringing the lab files up to date."
  let content = {||
    let files = ["*.lab.json" "*.lab.yaml" "*.lab.bin"]
    $"(^git ls-files --stage -- ...$files)(^git diff -- ...$files)" | hash sha256
  }
  let files = do $content
  try {
    bring-up-to-date $inventory $plan $team $data $seen []
    # The shell starts a lab VM from the project as it was when the shell
    # was evaluated.
    if (do $content) != $files {
      print --stderr "The lab files changed: lab VMs start with them from the next shell."
    }
  } catch {|error|
    mkdir $data
    state $inventory $plan $team | insert failed $project | to json | save-atomic $seen
    print --stderr $"($error.msg)\nThe lab files are not up to date. Run idr-rotate-keys --initialize --lab to try again."
  }
}

def bring-up-to-date [inventory: record, plan: any, team: string, data: path, seen: path, command: list<string>] {
  $inventory.machines | each {|machine| create-machine-keys $machine } | ignore
  mkdir $data
  create-public-halves $plan $inventory.root $data
  # As the shell itself is evaluated: an input that the project has not
  # locked yet stays so. Offline, as a local VM starts: the shell keeps what
  # its commands are built with, and these tools are built with the same.
  let built = ^nix --offline build --no-write-lock-file --no-link --print-out-paths $"($env.PRJ_ROOT)#idr.lab.idrEnvironment" | complete
  if $built.exit_code != 0 {
    error make {msg: $"Could not build the project's lab flavour:\n($built.stderr | str trim)"}
  }
  let environment = open ($built.stdout | str trim)

  mkdir $data
  # The lab tools' own records, such as what is pending, are apart from the
  # project's.
  let variables = $environment.env | merge {
    IDR_LAB: "1"
    PRJ_DATA_DIR: $data
    SOPS_CONFIG: ($env.PRJ_ROOT | path join $policy_file)
    PATH: ([$environment.bin] ++ $env.PATH)
  }
  with-env $variables {
    if $environment.policy != null {
      let policy = open --raw $environment.policy
      if not ($policy_file | path exists) or (open --raw $policy_file) != $policy {
        $policy | save-atomic $policy_file
      }
      # A file made with sops alone has everyone's key as its one recipient.
      run-external ...$environment.updateKeys
    }
    let maintained = try {
      # What a rotation has replaced is for the command alone.
      with-env {IDR_LAB_FOLLOW: ""} {
        for step in $environment.maintain {
          ^bash -ec $step
        }
      }
      true
    } catch {|error|
      # The command may be what repairs it, as idr-update-certs is for a
      # certificate whose issuer has changed.
      if ($command | is-empty) { error make {msg: $error.msg} }
      print --stderr $"The lab files are not up to date before ($command | first) runs."
      false
    }
    if $maintained {
      let after = state $inventory $plan $team
      $after | insert own (own $environment $plan) | to json | save-atomic $seen
      # A run that follows a rotation of the project's own values is not about these.
      if ($after.missing | is-not-empty) and not (following) {
        let fields = $after.missing | parse "{file}#{key}" | group-by file | transpose file fields
          | each {|group| $"  ($group.file): ($group.fields.key | str join ', ')" }
        print --stderr $"No lab value for:\n($fields | str join "\n")\nWrite each with sops, or set lab.generate for it and run idr-rotate-keys --initialize --lab."
      }
    }
    if ($command | is-not-empty) {
      exec ...$command
    }
  }
}
