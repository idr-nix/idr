{
  mdbookPackage,
  nixdocPackage,
}: {pkgs, ...}: {
  packages = [
    mdbookPackage
    nixdocPackage
    (pkgs.writeShellApplication {
      name = "idr-generate-docs";
      text = ''
        exec "$IDR_BACKGROUND_BUILD" generate "$@"
      '';
    })
  ];
}
