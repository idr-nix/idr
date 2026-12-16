pkgs:
pkgs.writers.writeNu "cilium-mounts" {
  makeWrapperArgs = ["--prefix" "PATH" ":" (pkgs.lib.makeBinPath (with pkgs; [coreutils findutils util-linux iproute2 iptables systemd]))];
} (builtins.readFile ./mounts.nu)
