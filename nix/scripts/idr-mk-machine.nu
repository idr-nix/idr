const script_path = path self

use idr-common.nu [host-data-dir]

def ipv4-number [address: string] {
  if $address !~ '^[0-9]{1,3}(\.[0-9]{1,3}){3}$' {
    error make {msg: $"Invalid IPv4 address: ($address)"}
  }
  let octets = $address | split row "." | into int
  if ($octets | any {|octet| $octet > 255}) {
    error make {msg: $"Invalid IPv4 address: ($address)"}
  }
  $octets | reduce --fold 0 {|octet, result| $result * 256 + $octet}
}

def microvm-ipv4-address [machine_name: string] {
  let idr_args = if $env.IDR_PATH? != null { ["--override-input" "idr" $env.IDR_PATH] } else { [] }
  let evaluated = nix eval --offline --json --no-write-lock-file ...$idr_args .#idr.microvm | complete
  if $evaluated.exit_code != 0 {
    error make {msg: $"Could not read .#idr.microvm. Update the project's IDR input to a version with MicroVM networking and make its inputs available locally.\n($evaluated.stderr | str trim)"}
  }
  let project = $evaluated.stdout | from json
  let subnet = $project.network.ipv4Subnet
  let parts = $subnet | split row "/"
  if ($parts | length) != 2 or $parts.1 !~ '^[0-9]{1,2}$' {
    error make {msg: $"Invalid MicroVM IPv4 subnet: ($subnet)"}
  }
  let prefix = $parts.1 | into int
  if $prefix > 30 {
    error make {msg: "MicroVM IPv4 subnet must have a prefix length from 0 to 30."}
  }
  let first = ipv4-number $parts.0
  let size = 2 ** (32 - $prefix)
  if $first mod $size != 0 {
    error make {msg: $"MicroVM IPv4 subnet must use its network address: ($subnet)"}
  }
  let last = $first + $size - 1
  let used = $project.machines | reject -o $machine_name | values
    | get ipv4Address | compact | each {|address| ipv4-number $address} | uniq | sort
  let current = $project.machines | get -o $machine_name | get -o ipv4Address
  if $current != null {
    let address = ipv4-number $current
    if $address > $first + 1 and $address < $last and $address not-in $used {
      return $current
    }
  }

  # Reserve the network, broadcast and host gateway (the first usable address).
  mut address = $first + 2
  for occupied in $used {
    if $occupied < $address { continue }
    if $occupied != $address { break }
    $address += 1
  }
  if $address >= $last {
    error make {msg: $"No free MicroVM IPv4 addresses in ($subnet)."}
  }
  let chosen = $address
  [24 16 8 0] | each {|shift| ($chosen // (2 ** $shift)) mod 256} | str join "."
}

# The directory of the disks of the machine's local VM, or of its lab VM. A
# data directory inherited from another project's shell, or a link, can lead to
# the disks and the bootstrap key of another machine.
def local-vm-dir [machine_name: string, lab: bool] {
  let relative = [(host-data-dir | path basename) $"(if $lab { 'lab-' })($machine_name)" "qemu"]
  let own_data_dir = $env.PRJ_ROOT | path expand | path join ".data"
  # Only the line end goes: a name can end in a blank.
  let data_dir = ^realpath --canonicalize-missing $env.PRJ_DATA_DIR | str trim --right --char "\n"
  let vm_dir = ^realpath --canonicalize-missing ($data_dir | path join ...$relative) | str trim --right --char "\n"
  if $data_dir != $own_data_dir or $vm_dir != ($own_data_dir | path join ...$relative) {
    error make {msg: $"Refusing to delete data of ($machine_name) outside ($own_data_dir). Its VM disks are in ($vm_dir), its bootstrap key pair is ($data_dir)/machine-host-key/($machine_name) and ($machine_name).pub. Enter the project's development shell from outside any other shell. If PRJ_DATA_DIR or a link leads there on purpose, delete the disks, the key pair and nix/machine/($machine_name) yourself, then run idr-mk-machine without --recreate."}
  }
  $vm_dir
}

def --wrapped main [
  --recreate (-r) # Recreate the generated machine configuration and setup keys, and delete the disks of its local VM.
  --system (-s): string = "x86_64-linux" # Nix system of the machine.
  --template (-t): string = "machine" # Machine template: machine or microvm.
  --help (-h) # Display the help message for this command.
  machine_name: string # Machine name; lowercase and dash-separated is recommended.
  ...copier_args # Additional arguments forwarded to Copier.
] {
  if "PRJ_ROOT" not-in $env {
    print "PRJ_ROOT environment variable is required."
    exit 1
  }

  let regex = "^[a-zA-Z0-9]([a-zA-Z0-9\\-_]*[a-zA-Z0-9])?$"

  if $machine_name !~ $regex {
    print $"Machine name should match regex ($regex)"
    exit 1
  }

  if $template not-in ["machine" "microvm"] {
    error make {msg: "Machine template must be machine or microvm."}
  }

  cd $env.PRJ_ROOT

  # lab-<machine> names the lab VM of a machine, and its disk directory.
  let namesake = [$"lab-($machine_name)"] ++ ($machine_name | parse --regex '^lab-(?<machine>.+)$' | get machine)
    | where {|name| "nix" | path join "machine" $name | path exists }
  if ($namesake | is-not-empty) {
    error make {msg: $"($machine_name) cannot be a machine beside ($namesake | first): lab-<machine> names the lab VM of a machine. Rename one of them."}
  }

  let arguments = (["--system" $system "--template" $template]
    ++ (if $recreate { ["--recreate"] } else { [] }) ++ [$machine_name] ++ $copier_args)
  if $template == "microvm" and $env.IDR_MK_MACHINE_INTERNAL_LOCKED? != $env.PRJ_ROOT {
    # Use a separate lock: Copier's setup tasks also acquire the project lock.
    mkdir $env.PRJ_DATA_DIR
    $env.IDR_MK_MACHINE_INTERNAL_LOCKED = $env.PRJ_ROOT
    exec flock --close --timeout 30 ($env.PRJ_DATA_DIR | path join ".idr-mk-machine.lock") $nu.current-exe -n --no-std-lib --no-history $script_path ...$arguments
  }

  # The lab VM gets new keys as well.
  let vm_dirs = if $recreate { [false true] | each {|lab| local-vm-dir $machine_name $lab } } else { [] }
  let locked = $env.IDR_MK_MACHINE_INTERNAL_VM_DIRS? | default "[]" | from json
  let vm_dir = $vm_dirs | where {|dir| $dir not-in $locked } | get -o 0
  if $vm_dir != null {
    # The VM and image exports hold this lock while they use the disks. Keep it
    # until the new keys exist: a VM started earlier would build disks with the old.
    mkdir $vm_dir
    $env.IDR_MK_MACHINE_INTERNAL_VM_DIRS = $locked | append $vm_dir | to json --raw
    try {
      (run-external "flock" "--close" "--nonblock" "--conflict-exit-code" "75" ($vm_dir | path join ".idr-qemu.lock")
        $nu.current-exe "-n" "--no-std-lib" "--no-history" $script_path ...$arguments)
    } catch {
      let code = $env.LAST_EXIT_CODE
      if $code == 75 {
        error make {msg: $"The VM disks in ($vm_dir) are in use. Stop the VM and image exports of ($machine_name) first."}
      }
      exit $code
    }
    return
  }

  # Read the current assignment before --recreate removes the machine.
  let network_args = if $template == "microvm" {
    ["-d" $"ipv4_address=(microvm-ipv4-address $machine_name)"]
  } else { [] }

  if $recreate {
    let machine_dir = $env.PRJ_ROOT | path join "nix" "machine" $machine_name

    if ($machine_dir | path exists) {
      print $"Removing existing machine directory: ($machine_dir)"
      rm -rf $machine_dir
    }

    # The new keys cannot unlock the VM's disks. A new lock file would not be held.
    for vm_dir in $vm_dirs {
      print $"Clearing the VM disk directory: ($vm_dir)"
      ^find $vm_dir -mindepth 1 -maxdepth 1 "!" -name ".idr-qemu.lock" -exec rm -rf "{}" "+"
    }

    if "PRJ_DATA_DIR" in $env {
      let host_key_dir = $env.PRJ_DATA_DIR | path join "machine-host-key"

      if ($host_key_dir | path exists) {
        let key_paths = [
          ($host_key_dir | path join $machine_name)
          ($host_key_dir | path join $"($machine_name).pub")
        ]

        $key_paths | where {|it| $it | path exists} | each {|it|
          print $"Removing key: ($it)"
          rm -f $it
        }
      }
    }
  }

  run-external copier copy "--trust" ($env.TEMPLATES_DIR | path join "machine") nix/machine "-d" $"name=($machine_name)" "-d" $"system=($system)" "-d" $"template=($template)" ...$network_args ...($copier_args)
}
