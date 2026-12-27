{config}:
assert config.recursionMode == "search"; let
  package = name: attributes:
    attributes
    // {
      inherit name;
      type = "derivation";
    };
in {
  lib.showAttrPath = builtins.concatStringsSep ".";
  runner = package "runner" {meta.mainProgram = "relay";};
  platform-check = package "platform-check" {meta.description = builtins.currentSystem;};
  yankee = package "yankee" {meta.description = "Federation";};
  zulu = package "zulu" {meta.description = "Federation";};
  unavailable = package "unavailable" {
    meta = {
      description = "Federation";
      unsupported = true;
    };
  };
  throwing = package "throwing" {version = throw "unsupported system";};
  walked = {
    recurseForDerivations = true;
    nested = package "nested" {meta.description = "Walked package set";};
  };
  unwalked.hidden = package "hidden" {meta.description = "Walked package set";};
}
