# Derivations for the checks, which build in a second from /bin/sh alone:
# the output holds `text` and `salt`, after `sleep` seconds, and the output
# of `input`, the arguments of another such derivation, when given; `fail`
# fails the build; `features` are required. `coreutils` gives the builder
# `sleep` and `cat`.
let
  self = {
    name ? "test",
    text ? name,
    sleep ? 0,
    fail ? false,
    features ? [],
    input ? null,
    salt ? "",
    coreutils ? null,
  }:
    derivation {
      inherit name;
      system = builtins.currentSystem;
      # The sandbox's /bin/sh finds no other program.
      PATH =
        if coreutils == null
        then "/path-not-set"
        else "${coreutils}/bin";
      builder = "/bin/sh";
      args = [
        "-c"
        (
          (
            if sleep > 0
            then "sleep ${toString sleep}; "
            else ""
          )
          + (
            if fail
            then "echo failing on purpose >&2; exit 1"
            else "echo ${text} ${salt} > $out"
          )
          + (
            if input == null
            then ""
            else "; cat ${self (input // {inherit coreutils;})} >> $out"
          )
        )
      ];
      requiredSystemFeatures = features;
    };
in
  self
