_: {
  perSystem = {pkgs, ...}: let
    tool = name:
      pkgs.writers.writeNuBin name ''
        def --wrapped main [...arguments] { print $"${name}:($arguments | str join ' ')" }
      '';
  in {
    idr.documentation.mdbook.package = tool "mdbook";
    idr.documentation.nixdoc.package = tool "nixdoc";
    idr.search.nixd.package = tool "nixd";
  };

  flake.modules.nixos.documentation-example = {lib, ...}: {
    options.services.documentationExample.greeting = lib.mkOption {
      type = lib.types.str;
      default = "Hello from the project";
      description = "Greeting shown by the documentation search example.";
    };
  };
}
