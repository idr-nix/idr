{
  mdbookPackage,
  nixdocPackage,
}: {pkgs, ...}: let
  deferredTool = pkgs.callPackage ../devshell/deferred-tool.nix {};
in {
  packages = [
    (deferredTool "mdbook" mdbookPackage)
    (deferredTool "nixdoc" nixdocPackage)
    (pkgs.writeShellApplication {
      name = "idr-generate-docs";
      text = ''
        exec "$IDR_BACKGROUND_BUILD" generate "$@"
      '';
    })
  ];
}
