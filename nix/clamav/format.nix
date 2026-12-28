top: let
  inherit (top) lib idr-lib;
  scalar = lib.types.oneOf [idr-lib.types.settingsSecret lib.types.bool lib.types.int lib.types.str];
in {
  type = lib.types.attrsOf (lib.types.nullOr (lib.types.either scalar (lib.types.listOf scalar)));

  mk = {
    pkgs,
    package,
    program,
    settings,
  }:
    assert lib.assertOneOf "program" program ["clamd" "freshclam"]; let
      secretSettings = idr-lib.secretSettings {
        inherit pkgs settings;
        name = program;
      };
      format = pkgs.writers.writeNu "clamav-format" (builtins.readFile ./format.nu);
      # The service runs the formatter through this link, so that it cannot be
      # built with settings that fail the check.
      checkedFormat = pkgs.runCommand "${program}-format" {} ''
        ${format} check ${lib.getExe' package "clamconf"} ${secretSettings.placeholders} ${program}.conf
        ln -s ${format} $out
      '';
    in {
      inherit (secretSettings) secrets restartTargets credentials;
      render = output: [
        (secretSettings.render "${output}.json")
        "${checkedFormat} render ${output}.json ${output}"
      ];
    };
}
