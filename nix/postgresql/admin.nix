# `idr-postgresql <service> [program] [arguments]`: a program of a member as
# its service's user, in the member's network and with its configuration.
{
  lib,
  writers,
  systemd,
}:
writers.writeNuBin "idr-postgresql" {
  makeWrapperArgs = ["--prefix" "PATH" ":" (lib.makeBinPath [systemd])];
} (builtins.readFile ./scripts/admin.nu)
