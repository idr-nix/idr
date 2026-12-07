{
  lib,
  writeTextFile,
  json-docs,
  input-json-docs,
  project,
  system,
}: let
  optionsFile = import ./option-indexes.nix {
    inherit lib json-docs input-json-docs project system;
  };
  passthru = {inherit json-docs input-json-docs optionsFile;};
in
  # Export the option providers without forcing the manifest's contents.
  (writeTextFile {
    name = "idr-option-docs.json";
    text = builtins.toJSON optionsFile;
  }).overrideAttrs {inherit passthru;}
