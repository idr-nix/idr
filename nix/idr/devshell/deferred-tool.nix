{
  lib,
  writers,
  stdenv,
}: name: package: let
  tool = lib.getBin package;
  output = builtins.toJSON (builtins.unsafeDiscardStringContext tool.outPath);
  attribute = "packages.${stdenv.hostPlatform.system}.default.passthru.tools.${name}";
in
  writers.writeNuBin name ''
    def --wrapped main [...arguments] {
      let tool = if (${output} | path join bin ${name} | path exists) { ${output} } else {
        ^nix build --no-write-lock-file --no-link --print-out-paths $"path:($env.IDR_TOOL_SOURCE)#${attribute}" | str trim
      }
      # Keep companion programs, such as mdBook preprocessors, reachable.
      $env.PATH = $env.PATH | prepend ($tool | path join bin)
      exec ($tool | path join bin ${name}) ...$arguments
    }
  ''
