# NixOS option documentation for a Nixpkgs input. The options are evaluated
# while building, so evaluating a project needs only the input's source and
# builds each Nixpkgs revision's documentation once.
{
  lib,
  nix,
  nixosOptionsDoc,
  path,
  stdenv,
}: nixpkgs:
(nixosOptionsDoc {
  options = {};
  warningsAreErrors = false;
})
.optionsJSON
.overrideAttrs (previous: {
  nativeBuildInputs = previous.nativeBuildInputs ++ [(lib.getBin nix)];
  buildCommand =
    ''
      NIX_STATE_DIR="$TMPDIR" NIX_PATH= nix-instantiate --eval --raw \
        --arg nixpkgs ${nixpkgs} --arg tooling ${path} \
        --argstr system ${lib.escapeShellArg stdenv.hostPlatform.system} \
        ${./nixos-options-json.nix} > "$TMPDIR/options.json"
      optionsPath=$TMPDIR/options.json
    ''
    + previous.buildCommand;
})
