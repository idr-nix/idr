use idr-sops.nu [patch]

def main [
  --no-disk-key # Skip the disk encryption key for an unencrypted machine template.
  machine_name: string
] {
  if "PRJ_ROOT" not-in $env {
    print "PRJ_ROOT environment variable is required."
    exit 1
  }

  ulimit --core-size 0
  cd $env.PRJ_ROOT
  let idr_args = if $env.IDR_PATH? != null { ["--override-input" "idr" $env.IDR_PATH] } else { [] }

  if not ($env.PRJ_ROOT | path join "nix/machine" $machine_name | path exists) {
    print "Machine configuration does not exists"
    exit 1
  }

  let machine_dir = ($env.PRJ_ROOT | path join "nix/machine" $machine_name)
  let secrets_path = $machine_dir | path join "secrets.enc.json"
  let disk_key_path = $machine_dir | path join "disk-key.enc.json"
  let secrets = if ($secrets_path | path exists) {open $secrets_path} else {{}}

  mut changes = {}
  mkdir ($env.PRJ_DATA_DIR | path join "machine-host-key")
  let ssh_key_path = ($env.PRJ_DATA_DIR | path join $"machine-host-key/($machine_name)")
  if "ssh_host_ed25519_key" not-in $secrets {
    if not ($ssh_key_path | path exists) {
      ssh-keygen -t ed25519 -N "" -C $machine_name -f $ssh_key_path
    }
    chmod 0600 $ssh_key_path $"($ssh_key_path).pub"

    let ssh_pub_key = open --raw $"($ssh_key_path).pub" | lines | first
    let public = {
      ssh_host_ed25519_key_pub_unencrypted: $ssh_pub_key
      ssh_host_ed25519_key_age_pub_unencrypted: ($ssh_pub_key | ssh-to-age)
    }
    # The first SOPS policy needs the machine's public identity. Publish
    # that alone before adding any private values with the encrypted editor.
    if "sops" not-in $secrets {
      $secrets | merge $public | save -f $secrets_path
      git add $secrets_path
      try {
        do --capture-errors {
          nix --offline -L develop --no-write-lock-file ...$idr_args -c true
          sops --encrypt --in-place $secrets_path
          sops --decrypt $secrets_path | ignore
        }
      } catch {|err|
        $secrets | save -f $secrets_path
        error make $err.raw
      }
    }

    $changes = $public | insert ssh_host_ed25519_key (open --raw $ssh_key_path)
  }

  if "initrd_ssh_host_ed25519_key" not-in $secrets {
    let tmp_dir = ^mktemp --directory --tmpdir idr-initrd-ssh.XXXXXXXXXX | str trim
    let key = $tmp_dir | path join "ssh_host_ed25519_key"
    let pair = try {
      do --capture-errors { ssh-keygen -q -t ed25519 -N "" -C $machine_name -f $key }
      {
        initrd_ssh_host_ed25519_key: (open --raw $key)
        initrd_ssh_host_ed25519_key_pub_unencrypted: (open --raw $"($key).pub" | lines | first)
      }
    } finally {
      ^rm --recursive --force -- $tmp_dir
    }
    $changes = $changes | merge $pair
  }

  if "root_password" not-in $secrets {
    let root_password = random chars --length 64
    $changes = $changes | merge {
      root_password_hash_unencrypted: ($root_password | mkpasswd --stdin)
      root_password: $root_password
    }
  }

  if ($changes | is-not-empty) and not (patch $secrets_path $changes --sort) {
    error make {msg: $"Cannot initialize ($secrets_path) with this SOPS identity."}
  }

  if not $no_disk_key and (not ($disk_key_path | path exists) or "disk_key" not-in (open $disk_key_path)) {
    let disk_key = random chars --length 64
    let encrypted = {
      disk_key: $disk_key
      disk_key_hash_unencrypted: ($disk_key | hash sha256)
    } | to json | sops encrypt --filename-override $disk_key_path
    $encrypted | save --force $disk_key_path
    git add $disk_key_path
  }

  # Regenerate .sops.yaml
  nix --offline -L develop --no-write-lock-file ...$idr_args -c true
}
