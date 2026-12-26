{
  expectedDisks,
  diskoMode ? "disko",
  nonInteractive ? false,
  ...
} @ args: let
  inherit (import ./idr-target.nix (builtins.removeAttrs args ["expectedDisks" "diskoMode" "nonInteractive"])) meta pkgs profile;
  disks = map (disk: disk.path) (builtins.attrValues meta.disko.disks);
  prompts = meta.disko.passwordPrompts or [];
  prepareHostId = pkgs.lib.optionalString ((meta.disko.hostId or null) != null) ''
    do --capture-errors {
      ^${pkgs.coreutils}/bin/install -m 0644 -- /run/idr-anywhere/hostid /etc/hostid
    }
  '';
  prepare = body:
    pkgs.writers.writeNu "idr-disko" ''
      def main [] {
        ${prepareHostId}
        ${body}
      }
    '';
  # nixos-anywhere may allocate a remote terminal even with IDR's -n.
  # Give the disk tools EOF without changing the SSH session or key uploads.
  run = script:
    if nonInteractive
    then ''"" | ^${script}''
    else "^${script}";
  diskoScript = formatMount: wipe:
  # EOF at a password prompt would otherwise trigger a wipe that also needs the password.
    assert pkgs.lib.assertMsg (!nonInteractive || prompts == [])
    "Unattended formatting cannot answer LUKS password prompts for ${pkgs.lib.concatStringsSep ", " prompts}. Supply a passwordFile or run idr-anywhere from a terminal without -n.";
      prepare (
        if diskoMode == "wipe"
        then run wipe
        else ''
          try {
            ${run "${formatMount}/bin/disko-format-mount"}
            null
          } catch {|error|
            # A wipe cannot fix an unavailable tool (126/127) or an interruption.
            if $error.exit_code? not-in 1..125 {
              error make $error.raw
            }
            print --stderr "Best-effort formatting failed. Retrying with a full disk wipe."
            ${run wipe}
          }
        ''
      );
in
  assert pkgs.lib.assertMsg (builtins.elem diskoMode ["disko" "wipe" "mount"])
  "idr-anywhere supports diskoMode disko, wipe or mount.";
  assert pkgs.lib.assertMsg (builtins.sort builtins.lessThan disks == builtins.sort builtins.lessThan expectedDisks)
  "The configured installation disks changed after inspection. Rerun idr-anywhere to inspect and confirm the updated disk selection."; {
    pkgs.system = meta.system;
    nix.settings = meta.nixSettings;
    system.build =
      {
        # Keep deploy-rs activation entrypoints in the first installed generation.
        toplevel = profile.path;
      }
      // (
        if diskoMode == "mount"
        then {
          mountScript = prepare "exec ${meta.mountScript}";
          mountScriptNoDeps = prepare "exec ${meta.mountScriptNoDeps}";
        }
        else {
          diskoScript = diskoScript meta.formatMount meta.diskoScript;
          diskoScriptNoDeps = diskoScript meta.formatMountNoDeps meta.diskoScriptNoDeps;
        }
      );
  }
